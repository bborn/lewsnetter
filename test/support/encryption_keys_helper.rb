# frozen_string_literal: true

# Runs a block with other Active Record encryption keys configured, as if the
# app had booted with them. Rails memoizes key providers in the default
# context and in each deterministic attribute's scheme, so both are reset.
module EncryptionKeysHelper
  def with_keys(keys)
    config = ActiveRecord::Encryption.config
    saved = %i[primary_key deterministic_key key_derivation_salt].index_with { |name| config.public_send(name) }
    apply_keys(keys)
    yield
  ensure
    apply_keys(saved)
  end

  private

  def apply_keys(keys)
    config = ActiveRecord::Encryption.config
    keys.each { |name, value| config.public_send(:"#{name}=", value) }
    ActiveRecord::Encryption.reset_default_context
    ActiveRecordEncryptionKeys::ENCRYPTED_ATTRIBUTES.each do |model_name, attribute|
      model_name.constantize.type_for_attribute(attribute).scheme.instance_variable_set(:@deterministic_key_provider, nil)
    end
  end
end
