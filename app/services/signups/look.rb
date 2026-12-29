module Signups
  # How the public pages look: the plain look of a team's block emails (PLAIN in
  # app/javascript/email_blocks/brand.js). The confirmation email gets its own
  # from EmailBlocks.brand_for.
  #
  # `Look.for` is the one place to plug in the team's brand kit.
  class Look
    PLAIN = {
      primary: "#1f2937", on_primary: "#ffffff", ink: "#18181b", quiet: "#52525b", paper: "#ffffff", canvas: "#e9e9ec",
      line: "#d4d4d8", field: "#85858e", problem: "#be123c",
      heading_font: "Helvetica, Arial, sans-serif", body_font: "Helvetica, Arial, sans-serif", heading_weight: 700, radius: "6px"
    }.freeze
    # Everything in it is ours, and it is the same for every form.
    SHEET = Rails.root.join("app/views/signups/style.css").read.freeze

    def self.for(_team) = new(PLAIN)

    def self.plain = new(PLAIN)

    def initialize(values)
      @values = values
    end

    # The policy on these pages forbids styles inside the HTML, so this is a file.
    def css
      variables = @values.map { |name, value| "--#{name.to_s.dasherize}:#{value}" }.join(";")
      ":root{#{variables}}\n#{SHEET}"
    end
  end
end
