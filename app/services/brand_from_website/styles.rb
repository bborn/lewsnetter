# frozen_string_literal: true

class BrandFromWebsite
  # Colors, fonts and button shape from a page's style sheets. A rough reading:
  # it looks at the rules that name things this page has, and lets them vote.
  class Styles
    LONGEST = 400
    MAX_RULES = 30_000
    # Rules inside rules inside rules. Past this it isn't a real style sheet.
    DEEPEST = 20
    BUTTON = /btn|button|cta/i
    BRAND_NAMES = /primary|brand|accent|theme|main|cta|button/
    SERIF = /georgia|times|garamond|playfair|merriweather|lora|baskerville|didot|bodoni|caslon|canela|tiempos|recoleta|cormorant|crimson|fraunces|ogg|serif|slab|freight ?(text|display)/
    SANS = /sans/
    MONO = /mono|courier|consolas|menlo/

    def initialize(doc, sheets)
      @doc = doc
      @variables = {}
      @votes = Hash.new(0.0)
      @fonts = {}
      @radii = []
      # Later rules win over earlier ones, as in a browser, but only roughly.
      rules = sheets.flat_map { |css| rules_in(css) }.first(MAX_RULES)
      rules.each { |selector, body| remember_variables(selector, body) }
      rules.each { |selector, body| judge(selector, body) }
      inline_styles.each { |selector, body| judge(selector, body, here: true) }
      vote(meta_color, 5)
    end

    def to_h
      {"ink" => @ink&.hex, "colors" => colors, "fonts" => @fonts.transform_values(&:first).presence, "site_fonts" => @fonts.transform_values(&:last).compact.presence, "radius" => radius}.compact
    end

    private

    ### Reading CSS

    # [selector, declarations] pairs. Splitting instead of matching keeps this as
    # fast as the text is long, also when a bracket or a comment never closes.
    def rules_in(css)
      css = css.split("/*").each_with_index.map { |piece, i| i.zero? ? piece : piece.partition("*/").last }.join(" ")
      outer = []
      css.split("}").each_with_object([]) do |chunk, rules|
        *openings, body = chunk.split("{", -1)
        return rules if outer.size + openings.size > DEEPEST
        outer.concat(openings.map { |opening| opening.strip.last(LONGEST) })
        rules << [outer.last, body] if openings.any? && outer.none? { |o| o.match?(/prefers-color-scheme: ?dark|\bprint\b|\.dark\b|\[data-theme/) }
        outer.pop
      end
    end

    def declarations(body)
      body.to_s.first(100_000).split(";").filter_map do |line|
        name, colon, value = line.partition(":")
        [name.strip.downcase, value.sub("!important", "").strip] if colon.present? && value.length <= LONGEST
      end
    end

    def inline_styles
      @doc.xpath("//*[@style and (self::body or self::h1 or self::a or self::button)]").first(300).map do |node|
        kind = (node.name == "button" || node["class"].to_s.match?(BUTTON)) ? "button" : node.name
        [kind, node["style"]]
      end
    end

    def remember_variables(selector, body)
      return unless body.include?("--")

      declarations(body).each { |name, value| @variables[name] ||= value if name.start_with?("--") }
    end

    def resolve(value)
      5.times do
        break unless value.include?("var(")
        value = value.sub(/var\( ?(--[\w-]+) ?(?:, ?([^()]*))?\)/) { @variables[$1] || $2.to_s }.first(LONGEST)
      end
      value
    end

    ### Judging

    def judge(selector, body, here: false)
      parts = here ? [selector] : selector.split(",").map(&:strip).select { |part| on_page?(part) }
      return if parts.empty?

      button = parts.any? { |part| part.match?(BUTTON) && !part.match?(/close|menu|toggle/) }
      link = parts.any? { |part| part == "a" || part.end_with?(" a") }
      body_text = parts.intersect?(%w[body html p :root])
      heading = parts.any? { |part| part.match?(/\Ah[12]\z/) }
      declarations(body).each do |name, value|
        case name
        when "background", "background-color"
          color = Color.parse(resolve(value).then { |v| v.match?(/\A(rgb|hsl|oklch)/) ? v : v.split.first.to_s })
          vote(color, button ? 6 : 0.3, dark_too: button)
        when "color"
          color = Color.parse(resolve(value))
          @ink = color if body_text && color && color.light < 0.1
          vote(color, link ? 3 : 0.2)
        when "font-family"
          note_font("body", value) if body_text
          note_font("heading", value) if heading
        when "border-radius"
          note_radius(value) if button
        else
          vote(Color.parse(resolve(value)), 4) if name.start_with?("--") && name.match?(BRAND_NAMES) && !name.match?(/wp--preset|--bs-|text|hover|contrast|foreground/)
        end
      end
    end

    # Do all the classes and ids in this selector appear on the page?
    def on_page?(selector)
      # Only how things look at rest.
      return false if selector.match?(/:(hover|focus|active|visited|disabled)/)

      names = selector.scan(/[.#]([\w-]+)/).flatten
      names.empty? ? selector.length < 60 : names.all? { |name| names_on_page.include?(name) }
    end

    def names_on_page
      @names_on_page ||= @doc.xpath("//*[@class or @id]").first(20_000).flat_map { |node| [node["id"], *node["class"].to_s.split] }.to_set
    end

    # Black and gray count only on a button, where they are a choice.
    def vote(color, weight, dark_too: false)
      return if color.nil?
      @votes[color.hex] += weight if color.colorful? || (dark_too && color.light < 0.15)
    end

    def meta_color
      Color.parse(@doc.at_css('meta[name="theme-color"]:not([media*="dark"])')&.[]("content"))
    end

    def note_font(role, value)
      stack = resolve(value).downcase
      return if stack.blank? || stack.match?(/\A(inherit|initial|unset)/)

      first = stack.split(",").first.to_s.delete("\"'").squish
      kind = if stack.match?(MONO) && !stack.match?(/sans-serif|system-ui/) then "Courier New"
      elsif first.match?(SERIF) && !first.match?(SANS) then "Georgia"
      elsif stack.match?(/(\A|, ?)serif\z/) then "Georgia"
      else "Helvetica"
      end
      # Named on the page only as plain words.
      own = first.titleize if first.match?(/\A[a-z0-9 -]{2,40}\z/) && !first.match?(/sans-serif|serif\z|system|monospace|\A(arial|helvetica|georgia|courier new)\z/)
      @fonts[role] = [kind, own]
    end

    def note_radius(value)
      first = resolve(value).split(%r{[\s/]}).first.to_s
      size = case first
      when /\A[\d.]+px\z/, "0" then first.to_f
      when /\A[\d.]+r?em\z/ then first.to_f * 16
      when /\A[\d.]+%\z/ then first.to_f.zero? ? 0 : 40
      end
      @radii << size.round.clamp(0, 40) if size
    end

    ### Results

    def colors
      ranked = @votes.sort_by { |_, votes| -votes }.map { |hex, _| Color.parse(hex) }
      primary = ranked.first
      return ({"ink" => @ink.hex} if @ink) unless primary

      accent = ranked.drop(1).first(8).find { |color| color.colorful? && color.unlike?(primary) }
      {"primary" => primary.hex, "accent" => (accent || primary.paler(0.82)).hex, "ink" => @ink&.hex}.compact
    end

    def radius = @radii.tally.max_by(&:last)&.first
  end
end
