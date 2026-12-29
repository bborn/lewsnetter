# frozen_string_literal: true

module EmailBlocks
  # Which merge tags an email made of blocks may hold, and how they are read.
  #
  # The compiled email has the author's tags in it. Two things have to stay true
  # once Liquid reads them: only the values change, never the markup around
  # them, and everything a tag prints is escaped by CampaignRenderer.
  module MergeTags
    Invalid = Class.new(StandardError)

    TAG = /\{\{.*?\}\}|\{%.*?%\}/m
    # CampaignRenderer also reads tags that are URL-encoded inside links.
    ANY_TAG = /#{TAG}|%7B%7B.*?%7D%7D/mi
    OPENING = /\{\{|\{%|%7B%7B/i
    BRACE = /[{}]|%7[bd]/i

    # Tags that print nothing themselves.
    ALLOWED = %w[if unless case for assign capture comment #].freeze
    ESCAPES = %w[escape h escape_once].freeze
    # Ours to fill in: the Footer block prints them.
    RESERVED = /unsubscribe_url|sender_postal_address/

    module_function

    # Text that is never read as a tag.
    def defuse(text)
      text.gsub(/\{(?=[{%])/, "{ ").gsub(/%7B(?=%7B)/i, "%7B ")
    end

    # Takes compiled HTML and returns it with its tags as Liquid needs them.
    # Raises Invalid, with a message for the author.
    def check!(html)
      readable = html.gsub(TAG) { |tag| CGI.unescapeHTML(tag).tap { |typed| no_braces!(typed[2...-2], typed) } }
      html.scan(CampaignRenderer::ENCODED_TAG) { |(inside)| no_braces!(CGI.unescape(inside), inside) }

      source = CampaignRenderer.liquid_source(readable)
      check_node(Liquid::Template.parse(source, error_mode: :lax).root)
      # Taking the tags out has to leave the same markup, whether they are found
      # by us or by Liquid. If not, a tag ended somewhere it only seemed to.
      raise Invalid, unfinished(html) if html.gsub(ANY_TAG, "").match?(OPENING) || html.gsub(ANY_TAG, "") != markup(source)
      readable
    rescue Liquid::Error => e
      raise Invalid, explain(e.message, html)
    end

    def no_braces!(inside, tag)
      raise Invalid, "#{tag.truncate(60)} has a brace inside it. Take out the { or }" if inside.match?(BRACE)
    end

    # The parts of a template that aren't tags, split up by Liquid itself.
    def markup(source)
      tokens = Liquid::ParseContext.new.new_tokenizer(source)
      out = +""
      while (token = tokens.shift)
        out << token unless token.start_with?("{{", "{%")
      end
      out
    end

    def check_node(node)
      case node
      when Liquid::Tag then check_tag(node)
      when Liquid::Variable
        names = Array(node.filters).map { |filter| Array(filter).first.to_s }
        raise Invalid, "the raw filter can't be used in blocks" if names.include?("raw")
        # The renderer doesn't escape a value again after one of these.
        raise Invalid, "#{(names & ESCAPES).first} has to be the last filter" if (names[0...-1] & ESCAPES).any?
      end
      node.nodelist.each { |child| check_node(child) } if node.respond_to?(:nodelist) && node.nodelist
    end

    def check_tag(node)
      raise Invalid, "{% #{node.tag_name} %} can't be used in blocks" unless ALLOWED.include?(node.tag_name)
      name = node.is_a?(Liquid::For) ? node.variable_name : node.instance_variable_get(:@to)
      raise Invalid, "#{name} is filled in for you and can't be changed" if name.to_s.match?(RESERVED)
    end

    # Whether an address holds the start of a tag, however it is written.
    def tag?(address)
      4.times do
        return true if address.match?(/\{[{%]/)
        address = Nokogiri::HTML5.fragment(%(<a href="#{address.gsub('"', "&quot;")}">)).at_css("a")["href"].gsub(/%7b/i, "{").gsub("%25", "%")
      end
      address.match?(/\{[{%]/)
    end

    # What a template gives a value of its own: [name, how] for every assign,
    # capture and for. Takes tags the way Liquid needs them, as check! returns
    # them: decoding one twice can turn it into another.
    def values_set(template)
      found = []
      source = lambda do |node|
        next node if node.is_a?(String)
        [(node.raw if node.respond_to?(:raw)), *(node.nodelist&.map(&source) if node.respond_to?(:nodelist))].compact.join("\n")
      end
      walk = lambda do |node|
        name = node.is_a?(Liquid::For) ? node.variable_name : node.instance_variable_get(:@to)
        found << [name.to_s, source.call(node)] if node.is_a?(Liquid::Tag) && name
        node.nodelist.each(&walk) if node.respond_to?(:nodelist) && node.nodelist
      end
      walk.call(parse(template).root)
      found
    end

    # The names an address reads, as it is and with its tags decoded once, like
    # check! does. Nil among them stands for any name.
    def names_read(address)
      [address, address.gsub(TAG) { |tag| CGI.unescapeHTML(tag) }].uniq.flat_map do |template|
        found = []
        Liquid::ParseTreeVisitor.for(parse(template).root).add_callback_for(Liquid::VariableLookup) { |lookup| found << (lookup.name if lookup.name.is_a?(String)) }.visit
        found
      rescue Liquid::Error
        [nil]
      end.uniq
    end

    def parse(template) = Liquid::Template.parse(CampaignRenderer.liquid_source(template), error_mode: :lax)

    # Liquid's messages are for programmers.
    def explain(message, html)
      case message
      when /'(\w+)' tag was never closed/ then "{% #{$1} %} is never closed. Add {% end#{$1} %} in the same text"
      when /[Uu]nknown tag 'end(\w+)'/, /'end(\w+)' is not a valid delimiter/ then "{% end#{$1} %} doesn't match a {% #{$1} %} in the same text"
      when /[Uu]nknown tag '(\w+)'/ then "{% #{$1} %} isn't a merge tag we know"
      when /Nesting too deep/ then "the merge tags are nested too deeply"
      when /not properly terminated/ then unfinished(html)
      else message.sub(/\ALiquid (syntax )?error( \(line \d+\))?: /, "")
      end
    end

    def unfinished(html)
      opening = html.gsub(ANY_TAG, "")[OPENING] || "{{"
      closing = {"{{" => "}}", "{%" => "%}"}.fetch(opening, "%7D%7D")
      "#{opening} starts a merge tag that never ends. Close it with #{closing}, or put a space between the two characters to show them as text"
    end
  end
end
