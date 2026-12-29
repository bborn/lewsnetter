# Re-encrypts everything written with the public development keys under the
# keys configured now (docs/self-hosting.md, "Rotating off the public
# encryption keys"). The web role runs it on boot through app:boot_backfills,
# before Puma starts, so an install that adds real keys is rotated by its next
# deploy; it is cheap when there is nothing to do.
#
# Rails cannot carry the public keys along as decrypt-only previous keys here:
# for deterministic attributes (both email columns) it writes and queries with
# the oldest previous scheme, so the emails would stay on the public keys. The
# salt is also a single global value, so the public keys are re-derived with
# their own salt (ActiveRecordEncryptionKeys.public_key_provider).
#
# Idempotent: a value that already decrypts with the current keys is left
# alone. Values neither key set can decrypt are counted, left as they are, and
# make the task exit non-zero.
#
# Usage: bin/rails encryption:rotate_from_public_keys [BATCH_SIZE=500]
namespace :encryption do
  desc "Re-encrypt data written with the public development keys under the configured keys"
  task rotate_from_public_keys: :environment do
    failed = ActiveRecordEncryptionKeys::Rotation.new(batch_size: Integer(ENV.fetch("BATCH_SIZE", 500))).run_and_report
    abort "[encryption] #{failed} values could not be decrypted with either key set; they were left as they are." if failed.positive?
  end

  desc "Run encryption:rotate_from_public_keys only if data under the public keys remains (used on boot)"
  task rotate_from_public_keys_if_pending: :environment do
    next unless ActiveRecordEncryptionKeys::Rotation.pending?

    failed = ActiveRecordEncryptionKeys::Rotation.new(batch_size: Integer(ENV.fetch("BATCH_SIZE", 500))).run_and_report
    # Booting matters more than a few unreadable values; report them instead.
    if failed.positive?
      message = "[encryption] #{failed} values could not be decrypted with either key set during rotation."
      Rails.logger.error(message)
      Sentry.capture_message(message, level: :warning) if defined?(Sentry) && Sentry.initialized?
    end
  end
end
