# frozen_string_literal: true

# Which merge tags an agent may put in a campaign's Markdown or MJML, a template
# or a sequence step. A person decides which details go into the address of a
# picture, so an agent can't add a tag there, change what a name in one stands
# for, or write a tag that could turn into markup. What the text already had
# stays. Emails made of blocks have the same rule in EmailBlocks::Agent.
#
# It looks at the finished HTML. Every tag is swapped for a marker, the email is
# built, and wherever a marker ends up, a subscriber's details would.
class AgentPictureRule
  Refused = Class.new(StandardError)

  MARKER = /lwtag[0-9a-f]{16}/
  # What an email app loads by itself. A link's href is followed by a person.
  LOADS = %w[src srcset imagesrcset poster background background-url data dynsrc lowsrc href].freeze
  LINKS = %w[a area mj-button mj-image mj-navbar-link mj-social-element mj-carousel-image].freeze
  # These print what a tag gives them as it is.
  PRINTS_SAFELY = %w[unsubscribe_url].freeze

  Found = Struct.new(:where, :text)

  # Raises Refused when `after` has something `before` didn't. `kind` is
  # :markdown, :mjml or :template.
  def self.check!(after, before: nil, kind: :mjml) = new(after, kind).check!(new(before, kind))

  attr_reader :tags

  def initialize(text, kind)
    @text = CampaignRenderer.liquid_source(text.to_s)
    @kind = kind
    @tags = {}
    @marked = mark(@text)
  end

  def check!(before)
    return if tags.empty?

    raise_for(unsafe_tags - before.unsafe_tags) { |message, _| message }
    raise_for(found - before.found) { |one| "#{one.where}: #{written(one.text).squish.truncate(160)}" }
    check_names!(before)
  end

  # Where the tags end up, other than in words and links.
  def found
    # In Markdown <{{ url }}> is a link, and HTML is left out.
    @found ||= [*(unquoted(@marked) unless @kind == :markdown), *look(html || @marked)].uniq
  end

  # Tags that can print markup: [message, tag].
  def unsafe_tags
    @unsafe_tags ||= nodes.filter_map do |node|
      message = problem(node)
      [message, node.raw] if message
    end
  end

  def values_set = @values_set ||= root ? EmailBlocks::MergeTags.values_set(@text) : []

  private

  def raise_for(new)
    raise Refused, yield(new.first) if new.any?
  end

  # A name a picture's address uses can't get another value.
  def check_names!(before)
    used = found.flat_map { |one| one.text.scan(MARKER) }.uniq.flat_map { |marker| EmailBlocks::MergeTags.names_read(tags.fetch(marker)) }
    return if used.empty?

    names = values_set.map(&:first)
    clash = used.include?(nil) ? names.first : (names & used).first
    return if clash.nil? || (values_set - before.values_set).empty?
    raise Refused, "the address of a picture uses “#{clash}”, and the email gives that a value of its own. assign, capture and for can't be added or changed then"
  end

  # Liquid finds the tags, so nothing it reads as one is missed.
  def mark(text)
    tokens = Liquid::ParseContext.new.new_tokenizer(text)
    out = +""
    while (token = tokens.shift)
      next out << token unless token.start_with?("{{", "{%")
      marker = "lwtag#{Digest::SHA256.hexdigest(token).first(16)}"
      tags[marker] = token
      out << marker
    end
    out
  end

  def written(text) = text.gsub(MARKER) { |marker| tags.fetch(marker, marker) }

  # Nil when it doesn't make an email. Then the source is looked at instead.
  def html
    return CampaignRenderer.markdown_html(@marked) if @kind == :markdown
    MjmlCompiler.compile(@marked).presence
  rescue EmailBlocks::Worker::Unavailable
    raise
  rescue EmailBlocks::Error, Mjml::Parser::ParseError
    nil
  end

  def look(html)
    unquoted(html) + Nokogiri::HTML5(html, max_tree_depth: -1, max_attributes: -1).xpath("//node()").flat_map do |node|
      # Outlook reads the tags in some comments.
      next look(node.content) if node.comment? && node.content.match?(MARKER)
      next [] unless node.element?
      css = [node["style"], (node.text if node.name.in?(%w[style mj-style]))].compact.flat_map { |rules| rules.split(/[;{}]/) }
      node.attribute_nodes.filter_map { |attribute| Found.new("a merge tag can't be in the address of a picture", attribute.value) if loads?(node, attribute) && attribute.value.match?(MARKER) } +
        css.grep(MARKER).map { |rule| Found.new("a merge tag can't be in a style, because a style can load a picture", rule.strip) }
    end
  end

  def loads?(node, attribute)
    name = attribute.name.downcase
    return node.name == "meta" if name == "content"
    LOADS.include?(name) && !(name == "href" && LINKS.include?(node.name))
  end

  # A tag in an HTML tag but outside quotes can add attributes of its own.
  def unquoted(html)
    html.gsub(/<(style|mj-style)\b.*?<\/\1/mi, "").scan(CampaignRenderer::START_TAG)
      .select { |tag| tag.gsub(/"[^"]*"|'[^']*'/, "").match?(MARKER) }
      .map { |tag| Found.new("a merge tag inside an HTML tag has to be in quotes", tag) }
  end

  # The renderer sends a text Liquid can't read as it is, with no details in it.
  def root
    return @root if defined?(@root)
    @root = begin
      Liquid::Template.parse(@text, error_mode: :lax).root
    rescue Liquid::Error
      nil
    end
  end

  def nodes
    all = []
    walk = lambda do |node|
      all << node if node.is_a?(Liquid::Tag) || node.is_a?(Liquid::Variable)
      node.nodelist.each(&walk) if node.respond_to?(:nodelist) && node.nodelist
    end
    walk.call(root) if root
    all
  end

  def problem(node)
    rules = EmailBlocks::MergeTags
    if node.is_a?(Liquid::Tag)
      return "{% #{node.tag_name} %} can't be used by an agent" unless rules::ALLOWED.include?(node.tag_name)
      name = node.is_a?(Liquid::For) ? node.variable_name : node.instance_variable_get(:@to)
      "#{name} is filled in for you and can't be changed" if name.to_s.match?(rules::RESERVED) || (@kind == :template && name.to_s == "body")
    else
      filters = Array(node.filters).map { |filter| Array(filter).first.to_s }
      return "the raw filter can't be used by an agent" if filters.include?("raw") && !ours?(node, filters)
      "#{(filters & rules::ESCAPES).first} has to be the last filter" if (filters[0...-1] & rules::ESCAPES).any?
    end
  end

  # {{ body | raw }} in a template and {{ unsubscribe_url | raw }} print what the
  # app itself fills in.
  def ours?(node, filters)
    lookup = node.name
    filters == ["raw"] && lookup.is_a?(Liquid::VariableLookup) && lookup.lookups.empty? &&
      lookup.name.in?((@kind == :template) ? [*PRINTS_SAFELY, "body"] : PRINTS_SAFELY)
  end
end
