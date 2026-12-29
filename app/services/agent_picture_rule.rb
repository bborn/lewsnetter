# frozen_string_literal: true

# Stops an agent from putting a merge tag in a picture's address by mistake. A
# person decides which details go there. Used for Markdown, MJML, templates and
# sequence steps, and for block emails that have such an address already.
#
# It builds the email the way a send does, for two made-up people who have
# nothing in common, and compares what an email app would load by itself. An
# address that isn't the same for both has somebody's details in it. What the
# email had before stays. Nothing is downloaded.
class AgentPictureRule
  Refused = Class.new(StandardError)

  TEMPLATE = "<mjml><mj-body>{{body}}</mj-body></mjml>"
  LOADS = %w[src srcset imagesrcset poster background data dynsrc lowsrc o:href xlink:href].freeze
  # A person follows any other href.
  HREF_LOADS = %w[link base image use].freeze
  # The tags that choose between parts of an email.
  CHOOSES = /\{%-?\s*(?:if|unless|elsif|else|endif|endunless|case|when|endcase)\b.*?%\}/m
  CSS_LOADS = /url\(\s*(?:"[^"]*|'[^']*|[^)]*)|@import[^;]*|image-set\([^;}]*/i

  class << self
    # Raises Refused when `after` has something `before` didn't. `kind` is
    # :markdown, :mjml or :template.
    def check!(after, before: nil, kind: :mjml)
      check_campaigns!(campaign(after, kind), (campaign(before, kind) if before.present?))
    end

    def check_campaigns!(after, before = nil)
      now = personal(after)
      return if now.empty?
      new = now.keys - (before ? personal(before).keys : [])
      raise Refused, "a merge tag can't be in the address of a picture: #{now[new.first].squish.truncate(200)}" if new.any?
    end

    private

    def campaign(text, kind)
      case kind
      when :markdown then Campaign.new(body_markdown: text, email_template: EmailTemplate.new(mjml_body: TEMPLATE))
      when :mjml then Campaign.new(body_mjml: text)
      when :template then Campaign.new(body_markdown: EmailTemplateCheck::SAMPLE_BODY, email_template: EmailTemplate.new(mjml_body: text))
      end
    end

    # The addresses with details in them, each with how the author would write it.
    def personal(campaign)
      text = campaign.body_blocks? ? EmailBlocks.compile(campaign).html : [campaign.body_markdown, campaign.body_mjml, campaign.email_template&.mjml_body].compact.join("\n")
      words = CampaignRenderer.liquid_source(text).scan(/\{\{.*?\}\}|\{%.*?%\}/m).flat_map { |tag| tag.scan(/[\w-]+\??/) }.uniq
      return {} if words.empty?

      # Once with everything filled in and once with only an email address,
      # because an email can be different for people we know little about. Both
      # again with every part in it, also those neither of the two would get.
      [campaign, (with_every_part(campaign) if text.match?(CHOOSES))].compact.product([words, nil]).map { |email, known|
        one, other = Person::PAIR.map { |ends| loaded(email, Person.new(ends, known)) }
        (one - other).index_with { |address| Person.written(address) }
      }.reduce(:merge)
    end

    # Not for blocks, where only what sets a value can change an address.
    def with_every_part(campaign)
      return if campaign.body_blocks?
      whole = ->(text) { text&.gsub(CHOOSES, "") }
      Campaign.new(body_markdown: whole[campaign.body_markdown], body_mjml: whole[campaign.body_mjml],
        email_template: (EmailTemplate.new(mjml_body: whole[campaign.email_template.mjml_body]) if campaign.email_template))
    end

    # Empty when it doesn't make an email: then there is nothing to send.
    def loaded(campaign, person)
      addresses(CampaignRenderer.new(campaign: campaign, subscriber: person).built_html).uniq
    rescue EmailBlocks::Worker::Unavailable
      raise
    rescue EmailBlocks::Error, Mjml::Parser::ParseError, LimitedLiquid::TooMuchWork
      []
    end

    def addresses(html) = in_page(Nokogiri::HTML5(html, max_tree_depth: -1, max_attributes: -1))

    def in_page(page)
      page.xpath("//node()").flat_map do |node|
        # Outlook reads the tags in some comments. They can start in the middle
        # of a table, and the HTML5 parser would leave those out.
        next in_page(Nokogiri::HTML4(node.content)) if node.comment? && node.content.match?(/\A\s*\[if/i)
        next [] unless node.element?
        css = [node["style"], (node.text if node.name == "style")].compact.flat_map { |rules| rules.scan(CSS_LOADS) }
        node.attribute_nodes.select { |attribute| loads?(node, attribute) }.map(&:value) + css
      end
    end

    def loads?(node, attribute)
      name = [attribute.namespace&.prefix, attribute.node_name].compact.join(":").downcase
      case name
      when "href" then HREF_LOADS.include?(node.name)
      when "content" then node["http-equiv"].present?
      else LOADS.include?(name)
      end
    end
  end

  # Stands in for a subscriber. Has a value for every word in the email's tags,
  # and no two people share one: not its length, its ends, or its number.
  class Person
    PAIR = [%w[71 7], %w[482 2934]].freeze

    # Has a value under any name or number, too, for {{ address.city }} and
    # {{ items[0].photo }}.
    class Detail < String
      def key?(_name) = true

      def [](*args)
        case args
        in [String => name] then Detail.new("#{self}#{name.gsub(/\W/, "")}#{self}")
        in [Integer => place] then Detail.new("#{self}#{place}")
        else super
        end
      end

      def first(*) = self

      def last(*) = self
    end

    def self.written(address)
      start, finish = PAIR.first
      address.gsub(/#{start}([a-z_][\w-]*?\??)#{finish}/i) { "{{ #{$1.downcase} }}" }.gsub("{{ email }}@{{ domain }}.example", "{{ email }}")
    end

    def initialize(ends, known)
      @ends = ends
      @known = known
    end

    def email = Detail.new("#{detail("email")}@#{detail("domain")}.example")

    def name = ("#{detail("first_name")} #{detail("last_name")}" if @known)

    def external_id = (detail("external_id") if @known)

    def custom_attributes = Array(@known).index_with { |word| detail(word) }

    def company = nil

    def team = nil

    # Everybody's unsubscribe link is their own.
    def persisted? = true

    def to_sgid(**) = detail("unsubscribe_url")

    private

    def detail(word) = Detail.new(@ends.join(word))
  end
end
