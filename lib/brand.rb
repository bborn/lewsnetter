# frozen_string_literal: true

require "active_support"
require "active_support/core_ext"
require "mail"
require "uri"

# The name, logo and sender an install shows its users, read from environment
# settings. Every default is the hosted app's own value, so an install that
# sets nothing looks and behaves as it always has. docs/self-hosting.md lists
# the settings.
#
# This file is required from config/application.rb and kept out of the
# autoloader, because locale files and initializers need it before autoloading
# is ready.
module Brand
  class InvalidSetting < StandardError; end

  DEFAULT_NAME = "Lewsnetter"
  DEFAULT_MCP_SERVER_NAME = "lewsnetter"
  DEFAULT_SESSION_COOKIE_NAME = "_lewsnetter_session"
  DEFAULT_SOURCE_REPO_URL = "https://github.com/bborn/lewsnetter"

  IMAGE_SETTINGS = %w[BRAND_LOGO BRAND_LOGO_DARK BRAND_ICON].freeze
  # A file under public/. No segment may start with a dot, so ".." can't
  # climb out of it.
  IMAGE_PATH = %r{\A(?:/[\w-][\w.-]*)+\.(?:svg|png|jpe?g|gif|webp|ico)\z}i
  STYLESHEET_PATH = %r{\A(?:/[\w-][\w.-]*)+\.css\z}i
  PUBLIC_PATH = File.expand_path("../public", __dir__)
  # A mounted BRAND_LOGO is attached to every system email.
  MAX_EMAIL_LOGO_BYTES = 1024 * 1024

  NAME_FORMAT = /\A[^<>{}"\\[:cntrl:]]{1,60}\z/
  HEX_COLOR = /\A#\h{6}\z/
  # orange-700. White text on DESIGN.md's orange-600 is only 3.56:1.
  DEFAULT_EMAIL_COLOR = "#C2410C"
  # The least contrast text needs against what is behind it (WCAG AA).
  MIN_CONTRAST = 4.5
  TOKEN_FORMAT = /\A[\w.-]{1,64}\z/

  class << self
    # LEWSNETTER_COMPANY already named the brand on the legal pages, so it
    # counts here too when BRAND_NAME isn't set. It never had any limits, so a
    # value that can't be the app's name is passed over, not refused.
    def name
      setting("BRAND_NAME") || setting("LEWSNETTER_COMPANY")&.then { |company| company[NAME_FORMAT] } || DEFAULT_NAME
    end

    def custom_name?
      name != DEFAULT_NAME
    end

    def custom?
      custom_name? || logo.present?
    end

    def logo
      image("BRAND_LOGO")
    end

    # For dark backgrounds. Falls back to the light logo.
    def logo_dark
      image("BRAND_LOGO_DARK") || logo
    end

    def icon
      image("BRAND_ICON")
    end

    # A stylesheet that sets the --brand-* variables: the app's colours and
    # font. docs/self-hosting.md lists them.
    def stylesheet
      versioned(setting("BRAND_STYLESHEET"))
    end

    # Emails need colours of their own: mail clients drop CSS variables.
    def email_button_color
      setting("BRAND_EMAIL_BUTTON_COLOR") || DEFAULT_EMAIL_COLOR
    end

    # White, or black on a colour too light for white. One of them always
    # reaches 4.5:1.
    def email_button_label_color
      (contrast_with_white(email_button_color) >= MIN_CONTRAST) ? "#FFFFFF" : "#000000"
    end

    def email_link_color
      setting("BRAND_EMAIL_LINK_COLOR") || DEFAULT_EMAIL_COLOR
    end

    # The logo for emails: an https URL, or the path on disk of a mounted
    # file. Nil for an SVG, which Gmail and Outlook don't show.
    def email_logo
      value = setting("BRAND_LOGO")
      return if value.nil? || value.split("?").first.downcase.end_with?(".svg")

      url?(value) ? value : public_file(value)
    end

    # In production this must be an address the system SES account can send from.
    def support_email
      setting("SUPPORT_EMAIL") ||
        Rails.application.credentials.dig(:system_mail, :from).presence ||
        "system@example.com"
    end

    # The name beside the address in the From line of system emails. Nil by
    # default: the address goes out on its own.
    def sender_name
      setting("BRAND_SENDER_NAME") || (name if custom_name?)
    end

    def email_from
      return support_email unless sender_name

      Mail::Address.new(support_email).tap { |from| from.display_name = sender_name }.format
    rescue Mail::Field::ParseError
      support_email
    end

    def mcp_server_name
      return setting("BRAND_MCP_NAME") if setting("BRAND_MCP_NAME")

      custom_name? ? name.parameterize.presence || "newsletter" : DEFAULT_MCP_SERVER_NAME
    end

    # Doesn't follow BRAND_NAME: changing it signs everybody out.
    def session_cookie_name
      setting("BRAND_SESSION_COOKIE") || DEFAULT_SESSION_COOKIE_NAME
    end

    def source_repo_url
      setting("SOURCE_REPO_URL") || DEFAULT_SOURCE_REPO_URL
    end

    def source_links?
      setting("BRAND_SOURCE_LINKS") != "false"
    end

    # Called at boot, so a typo stops a deploy with a clear message instead of
    # putting a broken logo on every page. Only checks the BRAND_ settings:
    # installs already run with whatever the older ones hold.
    def validate!
      errors = image_errors
      errors << stylesheet_error if stylesheet_error
      %w[BRAND_EMAIL_BUTTON_COLOR BRAND_EMAIL_LINK_COLOR].each do |key|
        next if setting(key).nil? || setting(key).match?(HEX_COLOR)
        errors << "#{key} must be a colour like #C2410C"
      end
      %w[BRAND_NAME BRAND_SENDER_NAME].each do |key|
        next if setting(key).nil? || setting(key).match?(NAME_FORMAT)
        errors << "#{key} must be at most 60 characters, without < > { } \" or \\"
      end
      %w[BRAND_MCP_NAME BRAND_SESSION_COOKIE].each do |key|
        next if setting(key).nil? || setting(key).match?(TOKEN_FORMAT)
        errors << "#{key} may only use letters, numbers, dots, dashes and underscores"
      end
      unless [nil, "true", "false"].include?(setting("BRAND_SOURCE_LINKS"))
        errors << "BRAND_SOURCE_LINKS must be true or false"
      end
      raise InvalidSetting, errors.join("; ") if errors.any?
    end

    private

    # Without a UTF-8 locale, Ruby reads the environment as raw bytes, and
    # "Café" can't be joined to other text.
    def setting(key)
      ENV[key].to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip.presence
    end

    def image(key)
      value = setting(key)
      (value && url?(value)) ? value : versioned(value)
    end

    # Files in public/ are cached for a year, so a mounted file's address
    # changes when the file does.
    def versioned(value)
      return if value.nil?

      file = public_file(value)
      File.file?(file) ? "#{value}?v=#{File.mtime(file).to_i}" : value
    end

    def stylesheet_error
      value = setting("BRAND_STYLESHEET")
      return if value.nil?

      file = public_file(value)
      if !value.match?(STYLESHEET_PATH)
        "BRAND_STYLESHEET must be the path of a stylesheet under public/, like /brand/theme.css"
      elsif !File.file?(file)
        "BRAND_STYLESHEET is #{value}, but there is no file at #{file}"
      elsif !File.realpath(file).start_with?("#{File.realpath(PUBLIC_PATH)}/")
        # Anyone can read it, so it can't be a way to a private file.
        "BRAND_STYLESHEET is #{value}, but that is a link to a file outside #{PUBLIC_PATH}"
      end
    end

    # The WCAG contrast ratio between white and a colour like #C2410C.
    def contrast_with_white(hex)
      red, green, blue = hex.scan(/\h\h/).map do |pair|
        value = pair.hex / 255.0
        (value <= 0.04045) ? value / 12.92 : ((value + 0.055) / 1.055)**2.4
      end
      1.05 / (0.2126 * red + 0.7152 * green + 0.0722 * blue + 0.05)
    end

    def image_errors
      errors = IMAGE_SETTINGS.filter_map do |key|
        value = setting(key)
        next if value.nil? || url?(value)

        if !value.match?(IMAGE_PATH)
          "#{key} must be an https:// URL or the path of an image under public/, like /brand/logo.svg"
        elsif !File.file?(public_file(value))
          "#{key} is #{value}, but there is no file at #{public_file(value)}"
        elsif !inside_public?(public_file(value))
          "#{key} is #{value}, but that is a link to a file outside #{PUBLIC_PATH}"
        elsif key == "BRAND_LOGO" && email_logo && File.size(email_logo) > MAX_EMAIL_LOGO_BYTES
          "BRAND_LOGO is attached to every email, so it must be at most 1 MB"
        end
      end
      errors << "BRAND_LOGO_DARK needs BRAND_LOGO" if setting("BRAND_LOGO_DARK") && !setting("BRAND_LOGO")
      errors
    end

    def url?(value)
      uri = URI.parse(value)
      uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
    rescue URI::InvalidURIError
      false
    end

    def public_file(path)
      File.join(PUBLIC_PATH, path)
    end

    # Links are followed first: the file is served to anyone and attached to
    # emails, so one pointing elsewhere could give away a private file.
    def inside_public?(file)
      File.realpath(file).start_with?("#{File.realpath(PUBLIC_PATH)}/")
    end
  end
end
