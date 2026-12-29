# Active Record encryption keys (Team::SesConfiguration's AWS credentials,
# Subscriber#email, Suppression#email).
#
# Keys come from credentials (`active_record_encryption.*`) or the
# AR_ENCRYPTION_* env vars. Development and test fall back to public keys
# committed in this repository; production refuses to boot without real ones
# unless the database already holds data under the public keys. All of that
# lives in lib/active_record_encryption_keys.rb.
require Rails.root.join("lib/active_record_encryption_keys").to_s

resolution = ActiveRecordEncryptionKeys.resolve(
  credentials: Rails.application.credentials.active_record_encryption,
  env: ENV
)

Rails.application.config.active_record.encryption.tap do |enc|
  enc.primary_key = resolution.keys[:primary_key]
  enc.deterministic_key = resolution.keys[:deterministic_key]
  enc.key_derivation_salt = resolution.keys[:key_derivation_salt]
end

if resolution.public? &&
    ActiveRecordEncryptionKeys.check_needed?(rails_env: Rails.env, env: ENV)
  # After initialization, so the models and the database are available.
  Rails.application.config.after_initialize do
    ActiveRecordEncryptionKeys.verify!(resolution, env: ENV)
  end
end
