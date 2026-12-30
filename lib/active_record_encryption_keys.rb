# frozen_string_literal: true

# Where the Active Record encryption keys come from, and what the app does when
# a non-development environment has no keys of its own.
#
# Keys are read per key from Rails credentials (`active_record_encryption.*`),
# then from env vars. Development and test fall back to PUBLIC_KEYS so a fresh
# checkout works without setup. PUBLIC_KEYS are in the public repository, so
# anything else (production, staging) must bring its own keys:
#
#   * no encrypted rows in the database yet (a fresh install): refuse to boot.
#   * rows already encrypted with PUBLIC_KEYS (an install from before this
#     check): boot on PUBLIC_KEYS so no data is lost, log an error on every
#     boot and report it to Sentry until the operator adds real keys. The next
#     web boot with real keys re-encrypts the data (Rotation, run from
#     app:boot_backfills).
#   * encrypted rows that PUBLIC_KEYS cannot decrypt: the real keys were lost
#     from the config, so refuse to boot rather than serve unreadable data.
#
# ALLOW_PUBLIC_ENCRYPTION_KEYS=1 lets an empty database boot on PUBLIC_KEYS
# (CI or a throwaway production-mode run). It never overrides the third case.
#
# Loaded by config/initializers/active_record_encryption.rb and ignored by the
# autoloader (see config/application.rb), because initializers run before
# autoloading is allowed.
module ActiveRecordEncryptionKeys
  PUBLIC_KEYS = {
    primary_key: "AKwB7gwGt9Cey0OMKrOwKqG6h0znY6E4",
    deterministic_key: "mUh08z2ICEro058D1ulGSMOplw7Wm2Xs",
    key_derivation_salt: "vAOB5XiD4juLclEzpDbh9hwRzjNz2bvX"
  }.freeze

  ENV_NAMES = {
    primary_key: "AR_ENCRYPTION_PRIMARY_KEY",
    deterministic_key: "AR_ENCRYPTION_DETERMINISTIC_KEY",
    key_derivation_salt: "AR_ENCRYPTION_KEY_DERIVATION_SALT"
  }.freeze

  ALLOW_ENV = "ALLOW_PUBLIC_ENCRYPTION_KEYS"

  # Every encrypted column, as [model name, attribute].
  ENCRYPTED_ATTRIBUTES = [
    ["Team::SesConfiguration", :encrypted_access_key_id],
    ["Team::SesConfiguration", :encrypted_secret_access_key],
    ["Subscriber", :email],
    ["Suppression", :email],
    ["Signup", :email],
    ["AI::Key", :api_key]
  ].freeze

  # Encrypted values are JSON envelopes that start with this.
  ENVELOPE_PREFIX = '{"p":'

  class MissingKeys < StandardError; end

  # keys: what the app will use. missing: names that fell back to PUBLIC_KEYS.
  Resolution = Data.define(:keys, :missing) do
    def public? = missing.any?
  end

  class << self
    def resolve(credentials:, env:)
      credentials = (credentials || {}).to_h.symbolize_keys
      missing = []
      keys = PUBLIC_KEYS.to_h do |name, public_value|
        value = credentials[name].presence || env[ENV_NAMES[name]].presence
        # A copy of the public value is no better than leaving it unset.
        if value.blank? || Array(value).include?(public_value)
          missing << name
          value = public_value
        end
        [name, value]
      end
      Resolution.new(keys:, missing:)
    end

    # Whether this boot should verify the keys at all. `bin/rails
    # db:encryption:init` and `credentials:edit` never run initializers, so
    # they need no exception here.
    def check_needed?(rails_env:, env:, generators_loaded: defined?(Rails::Generators))
      return false if rails_env.to_s.in?(%w[development test])
      # Docker build: `SECRET_KEY_BASE_DUMMY=1 bin/rails assets:precompile`.
      return false if env["SECRET_KEY_BASE_DUMMY"].present?
      # `bin/rails generate` and `destroy` load the generators before booting.
      return false if generators_loaded
      true
    end

    # Decides what to do once the database is reachable. Returns :real_keys,
    # :legacy_public_keys or :allowed_public_keys; raises MissingKeys otherwise.
    def verify!(resolution, env:, data_state: -> { encrypted_data_state })
      return :real_keys unless resolution.public?

      case data_state.call
      when :undecryptable
        raise MissingKeys, undecryptable_message(resolution)
      when :public_keys
        report(legacy_message(resolution))
        :legacy_public_keys
      else
        raise MissingKeys, missing_message(resolution) unless env[ALLOW_ENV] == "1"
        report("[encryption] #{ALLOW_ENV}=1: running on the public development encryption keys. " \
               "Only use this for CI or a throwaway database.")
        :allowed_public_keys
      end
    end

    # :none when no encrypted value exists, :public_keys when one decrypts with
    # the configured (public) keys, :undecryptable when one does not. Looks at
    # one row per column.
    def encrypted_data_state
      found = ENCRYPTED_ATTRIBUTES.filter_map { |model_name, attribute| sample_value(model_name.constantize, attribute) }
      return :none if found.empty?
      (found.all? { |value, type| decryptable?(value, type.key_provider) }) ? :public_keys : :undecryptable
    rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished
      :none
    end

    def decryptable?(value, key_provider)
      ActiveRecord::Encryption.encryptor.decrypt(value, key_provider:)
      true
    rescue ActiveRecord::Encryption::Errors::Decryption, ActiveRecord::Encryption::Errors::Encoding
      false
    end

    # A key provider that reads data written with PUBLIC_KEYS, whatever keys
    # and salt are configured now. Rails derives each key from its password
    # with the single global key_derivation_salt, so the old salt has to be
    # supplied explicitly once the salt changes. Before this check each key
    # fell back to its public value on its own, so an install may have mixed a
    # real password with the public salt, or the reverse; those pairs are
    # tried too.
    def public_key_provider(deterministic:)
      config = ActiveRecord::Encryption.config
      public_password = deterministic ? PUBLIC_KEYS[:deterministic_key] : PUBLIC_KEYS[:primary_key]
      configured_passwords = Array(deterministic ? config.deterministic_key : config.primary_key)
      public_salt = PUBLIC_KEYS[:key_derivation_salt]

      pairs = [[public_password, public_salt], [public_password, config.key_derivation_salt]] +
        configured_passwords.map { |password| [password, public_salt] }
      keys = pairs.uniq.map do |password, salt|
        ActiveRecord::Encryption::Key.new(key_generator(salt).derive_key_from(password))
      end
      ActiveRecord::Encryption::KeyProvider.new(keys)
    end

    # ActiveRecord::Encryption::KeyGenerator with a given salt. Built on first
    # use: loading ActiveRecord::Encryption while this file is required would
    # make Rails read the encryption config before the initializer has set
    # the keys.
    def key_generator(salt)
      @salted_key_generator ||= Class.new(ActiveRecord::Encryption::KeyGenerator) do
        def initialize(salt)
          super()
          @salt = salt
        end

        private

        def key_derivation_salt = @salt
      end
      @salted_key_generator.new(salt)
    end

    def configured_with_public_keys?
      config = ActiveRecord::Encryption.config
      Array(config.primary_key).include?(PUBLIC_KEYS[:primary_key]) ||
        Array(config.deterministic_key).include?(PUBLIC_KEYS[:deterministic_key]) ||
        config.key_derivation_salt == PUBLIC_KEYS[:key_derivation_salt]
    end

    private

    def sample_value(model, attribute)
      return unless model.table_exists?
      column = model.connection.quote_column_name(attribute)
      sql = model.unscoped.where("#{column} LIKE ?", "#{ENVELOPE_PREFIX}%").limit(1).select(attribute).to_sql
      value = model.connection.select_value(sql)
      [value, model.type_for_attribute(attribute)] if value
    end

    def report(message)
      # Production logs to STDOUT, so this is visible in `kamal app logs`.
      Rails.logger.error(message)
      Sentry.capture_message(message, level: :warning) if defined?(Sentry) && Sentry.initialized?
    end

    def setup_instructions(resolution)
      names = resolution.missing.map { |name| ENV_NAMES[name] }.join(", ")
      <<~TEXT.strip
        Missing: #{names}.
        Generate keys with `bin/rails db:encryption:init` and either add them to your
        credentials (`bin/rails credentials:edit`, under `active_record_encryption:` with
        primary_key, deterministic_key and key_derivation_salt) or set the env vars
        AR_ENCRYPTION_PRIMARY_KEY, AR_ENCRYPTION_DETERMINISTIC_KEY and
        AR_ENCRYPTION_KEY_DERIVATION_SALT. See docs/self-hosting.md.
      TEXT
    end

    def missing_message(resolution)
      "[encryption] Refusing to boot: no Active Record encryption keys are configured, and the " \
        "development keys in this repository are public.\n#{setup_instructions(resolution)}"
    end

    def legacy_message(resolution)
      "[encryption] This database was encrypted with the public development keys from the " \
        "Lewsnetter repository. Booting on them so no data is lost. To move it onto real keys: add the " \
        "keys, stop the app (`kamal app stop`), then deploy. The web role re-encrypts the data on boot " \
        "before it serves requests. See docs/self-hosting.md, \"Rotating off the public encryption keys\".\n" \
        "#{setup_instructions(resolution)}"
    end

    def undecryptable_message(resolution)
      "[encryption] Refusing to boot: the database holds encrypted values that the configured keys " \
        "cannot decrypt, so the keys this install encrypted them with are missing from its " \
        "configuration. Restore those keys.\n#{setup_instructions(resolution)}"
    end
  end

  # Moves every encrypted value written with PUBLIC_KEYS onto the configured
  # keys, in batches, one transaction per batch. See
  # lib/tasks/encryption.rake.
  class Rotation
    def initialize(batch_size: 500)
      @batch_size = batch_size
    end

    # Whether the configured keys are real and a column still holds data
    # written with PUBLIC_KEYS. Cheap enough for every boot: two rows per
    # column. #run works from the highest id down, so a run that stopped part
    # way leaves the lowest id behind. The highest id catches rows an old
    # container on the public keys inserted after a run.
    def self.pending?
      return false if ActiveRecordEncryptionKeys.configured_with_public_keys?
      ENCRYPTED_ATTRIBUTES.any? do |model_name, attribute|
        model = model_name.constantize
        next false unless model.table_exists?
        provider = nil
        %i[asc desc].any? do |direction|
          sql = scope(model, attribute).order(model.primary_key => direction).limit(1).select(attribute).to_sql
          value = model.connection.select_value(sql)
          provider ||= public_provider_for(model, attribute) if value
          value && ActiveRecordEncryptionKeys.decryptable?(value, provider)
        end
      end
    end

    def self.scope(model, attribute)
      column = model.connection.quote_column_name(attribute)
      model.unscoped.where("#{column} LIKE ?", "#{ENVELOPE_PREFIX}%")
    end

    def self.public_provider_for(model, attribute)
      ActiveRecordEncryptionKeys.public_key_provider(deterministic: model.type_for_attribute(attribute).deterministic?)
    end

    # Returns {"Model#attribute" => {rotated:, current:, failed:}}.
    def run
      if ActiveRecordEncryptionKeys.configured_with_public_keys?
        raise MissingKeys, "[encryption] Configure your own keys before rotating: at least one of the " \
          "configured keys is still a public development key. See docs/self-hosting.md."
      end

      ENCRYPTED_ATTRIBUTES.to_h do |model_name, attribute|
        model = model_name.constantize
        ["#{model_name}##{attribute}", rotate(model, attribute)]
      end
    end

    # Runs the rotation, prints a line per column, returns how many values
    # could not be decrypted.
    def run_and_report(io: $stdout)
      started = Time.current
      results = run
      results.each do |column, counts|
        io.puts "[encryption] #{column}: #{counts[:rotated]} rotated, #{counts[:current]} already current, #{counts[:failed]} unreadable"
      end
      io.puts "[encryption] rotation took #{(Time.current - started).round(1)}s"
      results.values.sum { |counts| counts[:failed] }
    end

    private

    def rotate(model, attribute)
      counts = {rotated: 0, current: 0, failed: 0}
      type = model.type_for_attribute(attribute)
      public_provider = self.class.public_provider_for(model, attribute)
      connection = model.connection
      column = connection.quote_column_name(attribute)

      self.class.scope(model, attribute).in_batches(of: @batch_size, order: :desc) do |batch|
        rows = connection.select_rows(batch.select(model.primary_key, attribute).to_sql)
        model.transaction do
          rows.each do |id, value|
            if ActiveRecordEncryptionKeys.decryptable?(value, type.key_provider)
              counts[:current] += 1
            elsif (clear = decrypt(value, public_provider))
              # type.serialize encrypts exactly as a normal save would, so
              # deterministic lookups match the new ciphertext. The array form
              # of update_all writes the value as given (a hash would encrypt it
              # a second time).
              # Matching on the old value skips a row someone changed since
              # it was read; a later run picks it up.
              changed = model.unscoped.where(model.primary_key => id).where("#{column} = ?", value)
                .update_all(["#{column} = ?", type.serialize(clear)])
              counts[:rotated] += changed
            else
              counts[:failed] += 1
            end
          end
        end
      end
      counts
    end

    def decrypt(value, key_provider)
      ActiveRecord::Encryption.encryptor.decrypt(value, key_provider:)
    rescue ActiveRecord::Encryption::Errors::Decryption, ActiveRecord::Encryption::Errors::Encoding
      nil
    end
  end
end
