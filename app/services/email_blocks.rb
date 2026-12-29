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
  # `held` is what held_pictures answers.
  Compiled = Struct.new(:html, :checks, :held, keyword_init: true)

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
      compile_doc(campaign.body_blocks, team: campaign.team, subject: campaign.subject, waiting: not_accepted(campaign))
    end

    # For an email that isn't a campaign. Whoever puts a picture in one names the
    # addresses that `waiting` holds back.
    def compile_doc(doc, team:, subject:, waiting: [])
      request = {doc: doc, brand: brand_for(team), subject: subject.to_s.first(Campaign::SUBJECT_MAX), waiting: waiting, held: {}}
      key = Digest::SHA256.hexdigest(request.to_json)
      known = @cache_lock.synchronize { @cache[key] } || remember(key, compile_or_problems(request))
      raise Error, known.problems if known.is_a?(Error)
      known
    end

    # Looks up once which of the campaign's pictures wait, for all the emails
    # built in the block. A send builds one per recipient.
    def with_same_pictures(campaign)
      return yield unless campaign.body_blocks?

      before = Thread.current[:email_blocks_pictures]
      Thread.current[:email_blocks_pictures] = {campaign: campaign}
      yield
    ensure
      Thread.current[:email_blocks_pictures] = before if campaign.body_blocks?
    end

    # Addresses of pictures in the email, and those a person hasn't said yes to
    # yet. The compiler puts a gray box where a waiting one goes.
    def pictures(doc)
      found = []
      each_block(doc) { |block| found << block.dig("props", "src") if block["type"] == "image" && block["props"].is_a?(Hash) }
      found.grep(String).compact_blank.uniq
    end

    def waiting_pictures(campaign)
      all = pictures(campaign.body_blocks)
      held = held_pictures(campaign)
      waiting = not_accepted(campaign)
      all.select { |address| waiting.include?(address) || held.key?(address) }
    end

    # Pictures whose address means something else than it says, because the email
    # itself gives a name in it another value: {address => name}. They wait until
    # that is taken out, whether someone said yes to them or not.
    def held_pictures(campaign)
      tagged = pictures(campaign.body_blocks).grep(AcceptedPicture::MERGE_TAG)
      return {} if tagged.empty?

      compile(campaign).held
    rescue Error
      tagged.index_with { nil }
    end

    # The team's brand kit, with its name and saved address.
    def brand_for(team)
      kit = team&.brand_kit&.to_brand || {}
      words = {name: kit[:name] || team&.name, address: PostalAddress.one_line(team&.ses_configuration&.physical_postal_address)}
      kit.merge(words.transform_values { |value| MergeTags.defuse(value.to_s.first(500)) })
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

    def footer?(doc)
      found = false
      each_block(doc) { |block| found ||= block["type"] == "footer" }
      found
    end

    private

    def not_accepted(campaign)
      kept = Thread.current[:email_blocks_pictures]
      kept = {} unless kept && kept[:campaign].equal?(campaign)
      kept[campaign.body_blocks] ||= AcceptedPicture.waiting(campaign, pictures(campaign.body_blocks))
    end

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

      html = MergeTags.check!(reply.fetch("html"))
      held = request[:held].presence || renamed(html, pictures(request[:doc]))
      return compile_now({**request, held: held}) if held != request[:held]

      Compiled.new(html: html.freeze, checks: reply.fetch("checks"), held: held)
    rescue MergeTags::Invalid => e
      raise Error, "the merge tags don't add up: #{e.message}"
    end

    # Read from the finished email, as Liquid will see it, so it makes no
    # difference where or how the other value was written.
    def renamed(html, addresses)
      tagged = addresses.grep(AcceptedPicture::MERGE_TAG)
      return {} if tagged.empty?

      in_email = MergeTags.names_set(html)
      tagged.filter_map do |address|
        set = in_email | MergeTags.names_set(address)
        next if set.empty?
        read = MergeTags.names_read(address)
        name = read.include?(nil) ? set.first : (read & set).first
        [address, name] if name
      end.to_h
    end

    def remember(key, compiled)
      @cache_lock.synchronize do
        @cache.shift while @cache.size >= CACHE_SIZE
        @cache[key] = compiled
      end
    end

    def each_block(doc, &block)
      Array(doc["blocks"]).grep(Hash).each do |b|
        block.call(b)
        Array(b["columns"]).flatten(1).grep(Hash).each(&block)
      end
    end
  end
end
