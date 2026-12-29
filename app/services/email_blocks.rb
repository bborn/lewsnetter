# frozen_string_literal: true

# Emails made of blocks (Campaign#body_blocks). The rules and the compiler are
# JavaScript in app/javascript/email_blocks, because the editor runs them in
# the browser. EmailBlocks::Worker runs the same files for Rails.
#
# An email is compiled once, with its Liquid tags left in, and CampaignRenderer
# fills in each recipient's details. Compiling per recipient would start the
# MJML compiler for every email.
module EmailBlocks
  Error = Class.new(StandardError)

  # What `compile` returns. `checks` are the editor's warnings, each
  # {"level" => "stop" | "fix", "id", "title", "detail"}, plus "legal" => true on
  # the unsubscribe link and address, which CampaignSendCheck judges itself.
  Compiled = Struct.new(:html, :checks, keyword_init: true)

  CACHE_SIZE = 20
  @cache = {}
  @cache_lock = Mutex.new

  class << self
    # Messages saying what is wrong with a campaign's blocks. Empty when they
    # make an email.
    def errors(campaign)
      doc = campaign.body_blocks
      problems = Worker.instance.call(action: "validate", doc: doc).fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      problems.presence || liquid_errors(doc).presence || compile_errors(campaign)
    end

    def compile(campaign)
      request = {doc: campaign.body_blocks, brand: brand_for(campaign.team), subject: campaign.subject.to_s}
      key = Digest::SHA256.hexdigest(request.to_json)
      @cache_lock.synchronize { @cache[key] } || remember(key, compile_now(request))
    end

    # The team's name and saved address on a plain look, until brand kits exist.
    def brand_for(team)
      {name: team&.name, address: PostalAddress.one_line(team&.ses_configuration&.physical_postal_address)}
        .transform_values { |value| value.to_s.gsub(/\{(?=[{%])/, "{ ") } # never read as a merge tag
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

    # Tag text is HTML-escaped inside a document ("default: &quot;there&quot;").
    # Liquid needs it as typed.
    LIQUID_TAG = /\{\{.*?\}\}|\{%.*?%\}/m

    def unescape_liquid(html)
      html.gsub(LIQUID_TAG) { |tag| CGI.unescapeHTML(tag) }
    end

    private

    def compile_now(request)
      reply = Worker.instance.call(action: "compile", **request)
      problems = reply.fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      raise Error, problems.first(3).join("; ") if problems.any?

      html = unescape_liquid(reply.fetch("html")).freeze
      # If Liquid can't read the whole email, CampaignRenderer would send it
      # with its tags showing and no working unsubscribe link.
      check_liquid(html)
      Compiled.new(html: html, checks: reply.fetch("checks"))
    rescue Liquid::SyntaxError => e
      raise Error, "the merge tags don't add up: #{e.message}"
    end

    def compile_errors(campaign)
      compile(campaign)
      []
    rescue Worker::Unavailable
      raise
    rescue Error => e
      [e.message]
    end

    def remember(key, compiled)
      @cache_lock.synchronize do
        @cache.shift while @cache.size >= CACHE_SIZE
        @cache[key] = compiled
      end
    end

    # Tags that can't print anything the renderer doesn't escape. `raw`, `echo`
    # and `cycle` can, and would put HTML past the allow-list for text.
    LIQUID_TAGS = %w[if unless case for break continue assign capture comment #].freeze
    ESCAPES = %w[escape h escape_once].freeze

    # Raises Liquid::SyntaxError for a tag that can't be read or isn't allowed.
    # Braces inside a tag are refused because Liquid and LIQUID_TAG could then
    # disagree about where it ends.
    def check_liquid(html)
      source = CampaignRenderer.liquid_source(html)
      if (tag = source.scan(LIQUID_TAG).find { |t| t[2...-2].match?(/[{}]|%7[bd]/i) })
        raise Liquid::SyntaxError, "#{tag.truncate(60)} has a brace inside it"
      end
      check_liquid_node(Liquid::Template.parse(source, error_mode: :lax).root)
    end

    def check_liquid_node(node)
      case node
      when Liquid::Tag
        raise Liquid::SyntaxError, "{% #{node.tag_name} %} can't be used in blocks" unless LIQUID_TAGS.include?(node.tag_name)
      when Liquid::Variable
        names = Array(node.filters).map { |filter| Array(filter).first.to_s }
        raise Liquid::SyntaxError, "the raw filter can't be used in blocks" if names.include?("raw")
        # The renderer doesn't escape a value again after one of these.
        raise Liquid::SyntaxError, "#{(names & ESCAPES).first} has to be the last filter" if (names[0...-1] & ESCAPES).any?
      end
      node.nodelist.each { |child| check_liquid_node(child) } if node.respond_to?(:nodelist) && node.nodelist
    end

    # Each block's tags have to stand on their own: a stray "{% if" would make
    # Liquid give up on the whole email, unsubscribe link included.
    def liquid_errors(doc)
      found = []
      each_block(doc) do |block|
        strings_in(block["props"]).each do |text|
          check_liquid(unescape_liquid(text))
        rescue Liquid::SyntaxError => e
          found << "#{block["type"]} #{block["id"]}: #{e.message}"
        end
      end
      found
    end

    def strings_in(value)
      case value
      when String then [value]
      when Array then value.flat_map { |v| strings_in(v) }
      when Hash then value.values.flat_map { |v| strings_in(v) }
      else []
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
