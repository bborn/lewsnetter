# frozen_string_literal: true

# Suggests a brand kit from a web page: name, colors, fonts, button shape and
# logos. Returns nil when the page gives nothing to go on.
#
# The page belongs to a stranger. Everything taken from it is a color, a number,
# a font from our own list, a short piece of plain text, or a picture we never
# open here: the browser gets it as a data: address and redraws it. Nothing in
# this file may take longer than the page is long, so there are no regular
# expressions that look ahead for something that may never come.
#
# That goes for searching the page too, and more so: the XML library holds up
# all of Ruby while it searches, so no time limit can stop it. Each search is one
# condition on one element. "header img" would search again from every header
# inside a header, and "a, b" compares everything both sides found.
class BrandFromWebsite
  PAGE_BYTES = 3_000_000
  CSS_BYTES = 1_000_000
  STYLE_SHEETS = 5
  LOGOS = 4
  LOGO_BYTES = 300_000
  # Pictures to look at. A logo is near the top.
  MAX_PICTURES = 2000
  PICTURES = {"image/png" => "image/png", "image/jpeg" => "image/jpeg", "image/webp" => "image/webp", "image/svg+xml" => "image/svg+xml"}.freeze
  SECONDS_TO_THINK = 10

  def initialize(website, fetch: PublicFetch.new)
    @website = website
    @fetch = fetch
  end

  def call
    page = @fetch.get(@website, types: ["text/html", "application/xhtml+xml"], max_bytes: PAGE_BYTES)
    @url = page.url
    styles = nil
    Timeout.timeout(SECONDS_TO_THINK) { @doc = Nokogiri::HTML5.parse(text(page.body)) }
    sheets = style_sheets
    Timeout.timeout(SECONDS_TO_THINK) { styles = Styles.new(@doc, sheets).to_h }
    found = {"name" => name, "logos" => logos(styles["ink"]), **styles}.compact_blank
    found if found.keys.intersect?(%w[logos colors fonts])
  rescue Timeout::Error, ArgumentError
    # ArgumentError is a page nested deeper than Nokogiri allows.
    nil
  end

  private

  def text(bytes) = bytes.dup.force_encoding(Encoding::UTF_8).scrub("")

  # What we can't read is left out. The rest of the page still counts.
  def optional
    yield
  rescue PublicFetch::Unreachable
    nil
  end

  def style_sheets
    inline = @doc.css("style").map(&:text)
    links = @doc.css("link[rel~=stylesheet][href]").reject { |link| link["media"].to_s.include?("print") }
    linked = links.first(STYLE_SHEETS).filter_map do |link|
      optional { text(@fetch.get(absolute(link["href"]), types: ["text/css"], max_bytes: CSS_BYTES).body) }
    end
    linked + inline
  end

  def absolute(address)
    Addressable::URI.join(@url, address.to_s.strip).to_s
  rescue Addressable::URI::InvalidURIError, ArgumentError, EncodingError, TypeError
    raise PublicFetch::Unreachable
  end

  ### Name

  def name
    title = @doc.at_css("head > title")&.text.to_s.first(300).squish
    # "Bowls and plates | Northlight": the name is most often the shorter end.
    ends = title.split(/ [|·•:–—-] /).then { |parts| [parts.first, parts.last] }.compact
    [meta("og:site_name"), described["name"], meta("application-name"), ends.min_by(&:length)]
      .map { |value| value.is_a?(String) ? value.first(300).squish : "" }.find { |value| value.present? && value.length <= 100 }
  end

  def meta(key) = @doc.at_xpath("//meta[@property='#{key}' or @name='#{key}']")&.[]("content")

  ORGANIZATIONS = /Organization|Business|Store|Corporation|Restaurant|Brand/

  # What the page says about its owner for search engines (JSON-LD).
  def described
    @described ||= @doc.css('script[type="application/ld+json"]').first(10).flat_map { |script|
      data = begin
        JSON.parse(script.text, max_nesting: 20)
      rescue JSON::ParserError
        nil
      end
      Array.wrap(data).flat_map { |item| item.is_a?(Hash) ? [item, *Array.wrap(item["@graph"])] : [] }
    }.find { |item| item.is_a?(Hash) && Array.wrap(item["@type"]).join(" ").match?(ORGANIZATIONS) } || {}
  end

  ### Logos

  def logos(ink)
    logo = described["logo"]
    logo = logo.first if logo.is_a?(Array)
    logo = logo["url"] || logo["contentUrl"] if logo.is_a?(Hash)
    candidates = [*logo_elements, (logo if logo.is_a?(String)), *@doc.css("link[rel~=apple-touch-icon][href]").map { |link| link["href"] }]
    candidates.compact.uniq.first(LOGOS * 2).lazy.filter_map { |candidate|
      candidate.is_a?(String) ? picture(candidate) : drawing(candidate, ink)
    }.first(LOGOS).uniq
  end

  def logo_elements
    top = @doc.xpath("//*[local-name()='img' or local-name()='svg']").first(MAX_PICTURES)
      .select { |node| near_the_top_or_named_logo?(node) }.first(60)
    top.sort_by.with_index { |node, i| [logo_like?(node) ? 0 : 1, i] }.first(6)
      .select { |node| logo_like?(node) || node.name == "img" }
      .filter_map { |node| (node.name == "svg") ? node : source(node) }
  end

  # Which pictures count at all. "brand" alone doesn't: that is often a partner's
  # logo, or a folder of photos.
  def near_the_top_or_named_logo?(node)
    %w[src alt].any? { |key| node[key].to_s.first(500).match?(/logo/i) } ||
      [node, *node.ancestors].any? { |n| %w[header nav].include?(n.name) || %w[class id].any? { |key| n[key].to_s.first(500).match?(/logo|navbar-brand/i) } }
  end

  def logo_like?(node)
    [node, *node.ancestors.first(3)].any? { |n| %w[class id alt src aria-label].any? { |key| n[key].to_s.first(500).match?(/logo|brand/i) } }
  end

  def source(img)
    [img["src"], img["data-src"], img["srcset"].to_s.split(/[\s,]/, 2).first].find { |src| src.present? && !src.start_with?("data:") }
  end

  def picture(address)
    reply = optional { @fetch.get(absolute(address), types: PICTURES.keys, max_bytes: LOGO_BYTES) } or return
    type = PICTURES[reply.type]
    "data:#{type};base64,#{Base64.strict_encode64(reply.body)}" if type && reply.body.present?
  end

  # A logo drawn in the page itself. One that borrows shapes from elsewhere on
  # the page would come out empty.
  def drawing(svg, ink)
    return if svg.at_xpath(".//*[local-name()='use']")

    # Nokogiri would write <svg:svg>, which browsers don't draw.
    svg.xpath("descendant-or-self::*").each { |node| node.namespace = nil }
    svg["xmlns"], svg["xmlns:xlink"] = "http://www.w3.org/2000/svg", "http://www.w3.org/1999/xlink"
    svg["color"] ||= ink || "#18181b"
    _, _, width, height = svg["viewBox"].to_s.first(100).split(/[\s,]+/).map(&:to_f)
    svg["width"], svg["height"] = width, height if width.to_f.positive? && height.to_f.positive?
    xml = svg.to_xml
    "data:image/svg+xml;base64,#{Base64.strict_encode64(xml)}" if xml.bytesize <= LOGO_BYTES
  end
end
