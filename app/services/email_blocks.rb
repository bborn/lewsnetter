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
  # {"level" => "stop" | "fix", "id", "title", "detail"}.
  Compiled = Struct.new(:html, :checks, keyword_init: true)

  CACHE_SIZE = 20
  @cache = {}
  @cache_lock = Mutex.new

  class << self
    # Messages saying what is wrong with a document. Empty when it is valid.
    def errors(doc)
      problems = Worker.instance.call(action: "validate", doc: doc).fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      problems.presence || liquid_errors(doc)
    end

    def compile(campaign)
      request = {doc: campaign.body_blocks, brand: brand_for(campaign.team), subject: campaign.subject.to_s}
      key = Digest::SHA256.hexdigest(request.to_json)
      @cache_lock.synchronize { @cache[key] } || remember(key, compile_now(campaign, request))
    end

    # The team's name and saved address on a plain look, until brand kits exist.
    def brand_for(team)
      {name: team.name.to_s, address: PostalAddress.one_line(team.ses_configuration&.physical_postal_address).to_s}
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

    def compile_now(campaign, request)
      reply = Worker.instance.call(action: "compile", **request)
      problems = reply.fetch("errors").map { |e| "#{e["path"]}: #{e["message"]}" }
      raise Error, "Campaign #{campaign.id} blocks didn't compile: #{problems.first(3).join("; ")}" if problems.any?

      Compiled.new(html: unescape_liquid(reply.fetch("html")).freeze, checks: reply.fetch("checks"))
    end

    def remember(key, compiled)
      @cache_lock.synchronize do
        @cache.shift while @cache.size >= CACHE_SIZE
        @cache[key] = compiled
      end
    end

    # Each block's tags have to stand on their own: a stray "{% if" would make
    # Liquid give up on the whole email, unsubscribe link included.
    def liquid_errors(doc)
      found = []
      each_block(doc) do |block|
        strings_in(block["props"]).each do |text|
          Liquid::Template.parse(unescape_liquid(text), error_mode: :lax)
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
