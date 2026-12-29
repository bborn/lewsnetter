module Signups
  # The brand kit's logo on a form's pages. The policy there allows only
  # pictures from the page's own host, so it's served at /f/<slug>/logo, and only
  # when it was uploaded here. A logo kept elsewhere leaves the page with the name.
  class Logo
    # A picture that is safe to open by itself, too. SVG isn't.
    TYPES = %w[image/png image/jpeg image/gif image/webp].freeze
    MAX_BYTES = 1.megabyte
    WIDEST = 240
    USUAL_WIDTH = 160

    # Nil without one that can be seen on the page's background.
    def self.for(team, look = Look.for(team))
      kit = team.brand_kit
      on_dark = look[:canvas_tone] == "dark"
      address = (kit&.logo_dark_url if on_dark) || (kit&.logo_url unless kit&.logo_tone == look[:canvas_tone])
      return unless address

      image = EmailImage.find_by_token(address[%r{/e/([^/?#]+)\z}, 1])
      blob = image.file.blob if image&.team_id == team.id
      new(blob, address, [kit.logo_width || USUAL_WIDTH, WIDEST].min) if blob && TYPES.include?(blob.content_type) && blob.byte_size <= MAX_BYTES
    end

    attr_reader :blob, :width

    def initialize(blob, address, width)
      @blob = blob
      @address = address
      @width = width
    end

    # It changes with the picture, so browsers may keep it.
    def version = Digest::SHA256.hexdigest(@blob.key).first(12)

    # For the owner's preview, where the form may not be on the web yet.
    def preview_path = URI.parse(@address).path
  end
end
