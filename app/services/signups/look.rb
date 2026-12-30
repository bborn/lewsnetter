module Signups
  # How a team's sign-up forms look, on their own pages and in the code for the
  # team's site: the colors, fonts and button of its brand kit. `formStyle` in
  # app/javascript/email_blocks/brand.js picks them, so that all of it can be
  # read. The confirmation email gets its own from EmailBlocks.brand_for.
  class Look
    PLAIN = {
      primary: "#1f2937", on_primary: "#ffffff", ink: "#18181b", quiet: "#52525b", link: "#1f2937", paper: "#ffffff", line: "#d4d4d8", canvas: "#e9e9ec", canvas_tone: "light",
      name: "#1f2937", canvas_quiet: "#52525b", field: "#85858e", problem: "#be123c",
      heading_font: "Helvetica, Arial, sans-serif", body_font: "Helvetica, Arial, sans-serif", heading_weight: 700, radius: "6px", field_radius: "6px", font_faces: ""
    }.freeze
    # They go into a style sheet and into style="" as they are, so nothing but
    # these gets in, whatever a brand kit has in it.
    COLOR = /\A#(?:\h{3}|\h{6})\z/
    FONT = /\A[A-Za-z' ,-]{1,100}\z/
    # What loads the brand's fonts from the app, on the page's own host.
    FACES = %r{\A(?:@font-face\{font-family:'[A-Za-z ]{1,40}';font-weight:[47]00(?: 700)?;(?:font-style:italic;)?font-display:swap;src:url\(/fonts/[a-z0-9-]+\.woff2\) format\('woff2'\)\}){0,8}\z}
    ALLOWED = {canvas_tone: /\A(?:dark|light)\z/, heading_font: FONT, body_font: FONT, heading_weight: /\A[1-9]00\z/, font_faces: FACES, radius: /\A\d{1,2}(?:\.\d+)?px\z/, field_radius: /\A\d{1,2}(?:\.\d+)?px\z/}.freeze
    # Everything in it is ours, and it is the same for every form.
    SHEET = Rails.root.join("app/views/signups/style.css").read.freeze
    # Changes with the code that picks, which is part of the key.
    VERSION = Digest::SHA256.hexdigest(%w[brand font_files].map { Rails.root.join("app/javascript/email_blocks/#{it}.js").read }.join).first(12).freeze

    class << self
      # A page must open when the colors can't be picked just now, so then it's plain.
      def for(team)
        look = team.brand_kit&.look
        return plain if look.blank?

        new(Rails.cache.fetch("signups/look/#{VERSION}/#{Digest::SHA256.hexdigest(look.to_json)}", expires_in: 1.week) { pick(look) })
      rescue EmailBlocks::Error => e
        Rails.logger.error("[Signups] a plain look for team=#{team.id}: #{e.message}")
        plain
      end

      def plain = new(PLAIN)

      private

      def pick(look)
        style = EmailBlocks::Compiler.call({action: "form_style", brand: look}, source: look).fetch("style").symbolize_keys.slice(*PLAIN.keys)
        bad = PLAIN.keys.reject { style[it].to_s.match?(ALLOWED.fetch(it, COLOR)) }
        raise EmailBlocks::Error, "the brand kit gave no usable #{bad.join(", ")}" if bad.any?
        style
      end
    end

    def initialize(values)
      @values = values
    end

    def [](name) = @values.fetch(name)

    # The policy on these pages forbids styles inside the HTML, so this is a file.
    def css
      variables = @values.except(:font_faces).map { |name, value| "--#{name.to_s.dasherize}:#{value}" }.join(";")
      "#{self[:font_faces]}:root{#{variables}}\n#{SHEET}"
    end
  end
end
