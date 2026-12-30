# frozen_string_literal: true

# Emails made of blocks (Campaign#body_blocks). The rules and the compiler are
# JavaScript in app/javascript/email_blocks, because the editor runs them in
# the browser. EmailBlocks::Compiler runs the same files for Rails.
#
# An email is compiled once, with its Liquid tags left in, and CampaignRenderer
# fills in each recipient's details. Compiling per recipient would start the
# MJML compiler for every email.
module EmailBlocks
  # `problems` are messages for the person or agent who wrote the blocks.
  class Error < StandardError
    attr_reader :problems

    def initialize(problems = self.class.name)
      @problems = Array(problems)
      super(@problems.first(3).join("; "))
    end
  end

  # What `compile` returns. `checks` are the editor's warnings, each
  # {"level" => "stop" | "fix", "id", "title", "detail"}, plus "legal" => true on
  # the unsubscribe link and address, which CampaignSendCheck judges itself.
  Compiled = Struct.new(:html, :checks, keyword_init: true)

  # CLIP in compile.js.
  GMAIL_CUTS_AT = 102 * 1024

  CACHE_SIZE = 20
  @cache = {}
  @cache_lock = Mutex.new

  class << self
    # Messages saying what is wrong with a campaign's blocks. Empty when they
    # make an email.
    def errors(campaign)
      compile(campaign)
      []
    rescue Worker::Unavailable
      raise
    rescue Error => e
      e.problems
    end

    def compile(campaign)
      compile_doc(campaign.body_blocks, team: campaign.team, subject: campaign.subject)
    end

    # For an email that isn't a campaign.
    def compile_doc(doc, team:, subject:)
      request = {doc: doc, brand: brand_for(team), subject: subject.to_s.first(Campaign::SUBJECT_MAX)}
      key = Digest::SHA256.hexdigest(request.to_json)
      known = @cache_lock.synchronize { @cache[key] } || remember(key, compile_or_problems(request))
      raise Error, known.problems if known.is_a?(Error)
      known
    end

    # The team's brand kit, with its name, saved address, and where the emails
    # load their fonts from: the host of the links and pictures in them.
    def brand_for(team)
      kit = team&.brand_kit&.to_brand || {}
      words = {name: kit[:name] || team&.name, address: PostalAddress.one_line(team&.ses_configuration&.physical_postal_address)}
      kit.merge(words.transform_values { |value| MergeTags.defuse(value.to_s.first(500)) }, fontsAt: "https://#{UnsubscribeUrlHelper.host_for(team: team)}#{EmailFonts::PATH}")
    end

    # Messages saying what is wrong with a brand kit's or an email's look.
    def look_errors(look)
      Compiler.call({action: "look", look: look}, source: look).fetch("errors").map { |e| "#{e["path"]} #{e["message"]}" }
    end

    # What a new email starts with.
    def starter
      block = ->(id, type, props, style = {}) { {"id" => id, "type" => type, "props" => props, "style" => style, "mobile" => {}} }
      {"v" => 1, "theme" => {}, "blocks" => [
        block.call("logo1", "logo", {"href" => ""}),
        block.call("heading1", "heading", {"text" => "Say the main thing here", "level" => 1}),
        block.call("text1", "text", {"text" => "<p>Hi {{ first_name | default: &quot;there&quot; }}, write two or three sentences on why this matters today.</p>"}),
        block.call("button1", "button", {"text" => "Read more", "href" => ""}),
        block.call("footer1", "footer", {"reason" => "You signed up for our emails."})
      ]}
    end

    # The words of the email, for excerpts.
    def plain_text(doc)
      texts = []
      each_block(doc) { |block| texts << block.dig("props", "text") }
      texts.compact.join(" ").gsub(/<[^>]+>/, " ").then { |text| CGI.unescapeHTML(text) }.squish
    end

    # Addresses of the pictures in it.
    def pictures(doc)
      found = []
      each_block(doc) { |block| found << block.dig("props", "src") if block["type"] == "image" }
      found.grep(String).compact_blank.uniq
    end

    def footer?(doc)
      found = false
      each_block(doc) { |block| found ||= block["type"] == "footer" }
      found
    end

    private

    # An email that is refused is remembered too, so asking again is free. A
    # compiler that is down says nothing about the email, and one that was slow
    # may not be next time.
    def compile_or_problems(request)
      compile_now(request)
    rescue Worker::Unavailable, Worker::TooSlow
      raise
    rescue Error => e
      e
    end

    def compile_now(request)
      reply = Compiler.call({action: "compile", **request}, source: request)
      raise Error, "together they are too large to send" if reply["megabytes"]
      problems = reply.fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      raise Error, problems if problems.any?

      # Each piece on its own first, which also says which block to fix.
      problems = reply.fetch("texts").filter_map do |piece|
        MergeTags.check!(piece["text"])
        nil
      rescue MergeTags::Invalid => e
        "#{piece["type"]} #{piece["id"]}: #{e.message}"
      end
      raise Error, problems.uniq if problems.any?

      Compiled.new(html: MergeTags.check!(reply.fetch("html")).freeze, checks: reply.fetch("checks"))
    rescue MergeTags::Invalid => e
      raise Error, "the merge tags don't add up: #{e.message}"
    end

    def remember(key, compiled)
      @cache_lock.synchronize do
        @cache.shift while @cache.size >= CACHE_SIZE
        @cache[key] = compiled
      end
    end

    def each_block(doc, &block)
      Array(doc["blocks"]).each do |b|
        block.call(b)
        Array(b["columns"]).flatten(1).each(&block)
      end
    end
  end
end
