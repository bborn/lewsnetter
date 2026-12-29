# frozen_string_literal: true

module EmailBlocks
  # Saves a block campaign's email while someone is typing in the editor.
  #
  # The editor says which version it started from. If the email was changed
  # somewhere else since (another tab, a teammate, an agent), nothing is saved
  # and the caller gets the newer email, so nobody's work is overwritten
  # without being asked.
  class Autosave
    CONTENT = %w[subject preheader body_blocks].freeze
    # Saves by one person within this long become one row in the audit history.
    WINDOW = 10.minutes

    # `state` is :saved, :conflict or :refused.
    Result = Struct.new(:state, :messages, keyword_init: true)

    # Names one version of the email's content.
    def self.revision(campaign)
      Digest::SHA256.hexdigest(campaign.attributes.slice(*CONTENT).sort.to_json).first(16)
    end

    # `drafts_only` is for agents: once a person has scheduled an email, what
    # goes out is what they saw.
    def initialize(campaign, whodunnit:, drafts_only: false)
      @campaign = campaign
      @drafts_only = drafts_only
      @whodunnit = whodunnit.to_s
    end

    def save(content, revision:)
      content = content.stringify_keys.slice(*CONTENT)
      return Result.new(state: :conflict) unless current?(revision)
      return not_a_draft if locked?

      # Checked first without the lock: compiling can take a second, and SQLite
      # has one writer. EmailBlocks remembers the answer for the save below.
      @campaign.assign_attributes(content)
      return refused unless @campaign.valid?
      @campaign.reload

      @campaign.with_lock { save_locked(content, revision) }
    end

    private

    def save_locked(content, revision)
      return Result.new(state: :conflict) unless current?(revision)
      return not_a_draft if locked?

      before = @campaign.versions.last
      return refused unless @campaign.update(content)

      saved = @campaign.versions.last
      fold(before, saved) if saved != before
      Result.new(state: :saved)
    end

    def current?(revision) = self.class.revision(@campaign) == revision

    def locked? = @drafts_only && !@campaign.draft?

    def not_a_draft
      Result.new(state: :refused, messages: ["This email is #{@campaign.status}, and only a draft can be changed here#{". A person can take it off the schedule first" if @campaign.scheduled?}."])
    end

    def refused
      Result.new(state: :refused, messages: @campaign.errors.map { |e| (e.attribute == :body_blocks) ? e.message : e.full_message })
    end

    # Merges the new history row into the one before it when both are this
    # person typing.
    def fold(before, saved)
      return unless before&.event == "update" && before.whodunnit == @whodunnit && before.created_at > WINDOW.ago

      older, newer = [before, saved].map { |version| changes_in(version) }
      return if older.nil? || newer.nil? || (older.keys - CONTENT).any?

      merged = older.merge(newer) { |_, was, now| [was.first, now.last] }
      before.update_columns(object_changes: PaperTrail.serializer.dump(merged))
      saved.delete
    end

    # Nil for a row that also holds times, which PaperTrail's YAML won't read
    # back. That is never only typing.
    def changes_in(version)
      PaperTrail.serializer.load(version.object_changes)
    rescue Psych::DisallowedClass
      nil
    end
  end
end
