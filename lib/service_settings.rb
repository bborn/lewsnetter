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
  # Used only with keys from the credentials file, where they were always the
  # defaults. With UPLOADS_ settings both buckets must be named.
  DEFAULT_BUCKET = "lewsnetter-uploads"
  DEFAULT_EMAIL_MEDIA_BUCKET = "lewsnetter-email-media"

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

      saved = Rails.application.credentials.system_mail
      return if saved.blank? || saved[:access_key_id].blank?

      {
        region: saved[:region] || DEFAULT_SYSTEM_MAIL_REGION,
        access_key_id: saved[:access_key_id],
        secret_access_key: saved[:secret_access_key]
      }
    end

    # Nil when neither place has a key: uploads then stay on the local disk.
    def uploads
      if (settings = from_environment(UPLOADS))
        refuse_partial!("File uploads", missing_names(UPLOADS, settings))
        unless http_url?(settings[:endpoint])
          raise InvalidSetting, "UPLOADS_ENDPOINT must be a URL that starts with https://"
        end
        return settings
      end

      saved = Rails.application.credentials.dig(:cloudflare, :r2_uploads)
      return if saved.blank? || saved[:access_key_id].blank?

      {
        access_key_id: saved[:access_key_id],
        secret_access_key: saved[:secret_access_key],
        # The backups' account, never a built-in one: that would send a second
        # install's files to the hosted app's account.
        endpoint: saved[:endpoint].presence || setting("LITESTREAM_REPLICA_ENDPOINT"),
        bucket: saved[:bucket] || DEFAULT_BUCKET,
        email_media_bucket: DEFAULT_EMAIL_MEDIA_BUCKET
      }
    end

    # Called when production boots.
    def validate!
      system_mail
      return unless uploads && uploads[:endpoint].blank?

      raise InvalidSetting, "File uploads have a key in the credentials file but no endpoint. " \
        "Add cloudflare.r2_uploads.endpoint to the credentials file, or set LITESTREAM_REPLICA_ENDPOINT"
    end

    private

    def from_environment(names)
      names.transform_values { |name| setting(name) }.compact.presence
    end

    def missing_names(names, settings)
      names.except(*settings.keys).values
    end

    def refuse_partial!(what, missing)
      return if missing.empty?

      raise InvalidSetting, "#{what} is only half set up. Missing: #{missing.join(", ")}"
    end

    # Kamal passes a secret left empty as "", which means not set.
    def setting(name)
      ENV[name].to_s.dup.force_encoding(Encoding::UTF_8).scrub("").strip.presence
    end

    def http_url?(value)
      uri = URI.parse(value)
      uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      false
    end
  end
end
