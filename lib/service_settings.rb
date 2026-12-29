# frozen_string_literal: true

require "active_support"
require "active_support/core_ext"
require "uri"

# The accounts an install uses for its own email (Amazon SES) and for uploaded
# files (Cloudflare R2). Each comes from environment settings, so an install
# can run without the encrypted credentials file, or else from credentials.
# docs/self-hosting.md lists the settings.
#
# A group of settings is all or nothing. Once one is set, the credentials file
# is ignored for that group and a missing setting stops the boot, so a key from
# one place never gets paired with a secret from the other.
#
# Errors name settings and never show their values: they end up in deploy logs.
#
# This file is required from config/application.rb and kept out of the
# autoloader, because config/environments and config/storage.yml need it before
# autoloading is ready.
module ServiceSettings
  class InvalidSetting < StandardError; end

  SYSTEM_MAIL = {
    access_key_id: "SYSTEM_MAIL_ACCESS_KEY_ID",
    secret_access_key: "SYSTEM_MAIL_SECRET_ACCESS_KEY",
    region: "SYSTEM_MAIL_REGION"
  }.freeze
  DEFAULT_SYSTEM_MAIL_REGION = "us-east-1"

  UPLOADS = {
    access_key_id: "UPLOADS_ACCESS_KEY_ID",
    secret_access_key: "UPLOADS_SECRET_ACCESS_KEY",
    endpoint: "UPLOADS_ENDPOINT",
    bucket: "UPLOADS_BUCKET",
    email_media_bucket: "UPLOADS_EMAIL_MEDIA_BUCKET"
  }.freeze
  # Used only with keys from the credentials file, when it doesn't name this
  # bucket. The hosted app relies on it.
  DEFAULT_EMAIL_MEDIA_BUCKET = "lewsnetter-email-media"

  # Cloudflare Turnstile, for sign-up forms without a confirmation email.
  BOT_CHECK = {site_key: "TURNSTILE_SITE_KEY", secret_key: "TURNSTILE_SECRET_KEY"}.freeze
  # https://developers.cloudflare.com/turnstile/troubleshooting/testing/
  BOT_CHECK_TEST_SECRETS = [1, 2, 3].map { |n| "#{n}x0000000000000000000000000000000AA" }.freeze
  BOT_CHECK_TEST_SITE_KEY = /\A[123]x0{20}(?:AA|AB|BB|FF)\z/

  class << self
    # Nil when neither place has a key. The From address is Brand.support_email.
    def system_mail
      if (settings = from_environment(SYSTEM_MAIL))
        # Without an address of its own the install would send as somebody else.
        missing = missing_names(SYSTEM_MAIL.except(:region), settings)
        missing << "SUPPORT_EMAIL" unless setting("SUPPORT_EMAIL")
        refuse_partial!("System email", missing)
        return {region: DEFAULT_SYSTEM_MAIL_REGION, **settings}
      end

      saved = from_credentials(:system_mail)
      keys = %i[access_key_id secret_access_key]
      refuse_partial_credentials!("System email", :system_mail, saved.slice(*keys), keys)
      return if saved[:access_key_id].nil?

      {region: DEFAULT_SYSTEM_MAIL_REGION, **saved.slice(:region, *keys)}
    end

    # Nil when neither place has a key: uploads then stay on the local disk.
    def uploads
      if (settings = from_environment(UPLOADS))
        refuse_partial!("File uploads", missing_names(UPLOADS, settings))
        refuse_unless_https!("UPLOADS_ENDPOINT", settings[:endpoint])
        return settings
      end

      saved = from_credentials(:cloudflare, :r2_uploads).slice(*UPLOADS.keys)
      return if saved.empty?

      refuse_partial_credentials!("File uploads", "cloudflare.r2_uploads", saved, UPLOADS.keys - [:email_media_bucket])
      refuse_unless_https!("cloudflare.r2_uploads.endpoint", saved[:endpoint])
      {email_media_bucket: DEFAULT_EMAIL_MEDIA_BUCKET, **saved}
    end

    # Nil when it isn't set up. Settings only, never the credentials file.
    def bot_check
      return unless (settings = from_environment(BOT_CHECK))

      refuse_partial!("The check for bots", missing_names(BOT_CHECK, settings))
      settings
    end

    # Called when production boots.
    def validate!
      system_mail
      uploads
      return unless (keys = bot_check)

      # They let everybody through.
      if BOT_CHECK_TEST_SECRETS.include?(keys[:secret_key]) || keys[:site_key].match?(BOT_CHECK_TEST_SITE_KEY)
        raise InvalidSetting, "TURNSTILE_SITE_KEY and TURNSTILE_SECRET_KEY are Cloudflare's published test keys. Production needs your own"
      end
    end

    private

    def from_environment(names)
      names.transform_values { |name| setting(name) }.compact.presence
    end

    # The values saved in one part of the credentials file, without blank ones.
    def from_credentials(*path)
      Rails.application.credentials.dig(*path).to_h.symbolize_keys.compact_blank
    end

    def missing_names(names, settings)
      names.except(*settings.keys).values
    end

    def refuse_partial!(what, missing)
      return if missing.empty?

      raise InvalidSetting, "#{what} is only half set up. Missing: #{missing.join(", ")}"
    end

    def refuse_partial_credentials!(what, path, saved, required)
      return if saved.empty?

      refuse_partial!("#{what} in the credentials file", (required - saved.keys).map { |key| "#{path}.#{key}" })
    end

    # Kamal passes a secret left empty as "", which means not set.
    def setting(name)
      ENV[name].to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip.presence
    end

    def refuse_unless_https!(name, value)
      uri = URI.parse(value)
      return if uri.is_a?(URI::HTTPS) && uri.host.present?

      raise InvalidSetting, "#{name} must be a URL that starts with https://"
    rescue URI::InvalidURIError
      # Its message repeats the value, so don't keep it as the cause either.
      raise InvalidSetting, "#{name} must be a URL that starts with https://", cause: nil
    end
  end
end
