# frozen_string_literal: true

require "test_helper"
require_relative "../support/encryption_keys_helper"

class ActiveRecordEncryptionTest < ActiveSupport::TestCase
  include EncryptionKeysHelper

  Keys = ActiveRecordEncryptionKeys
  REAL = {primary_key: "p" * 32, deterministic_key: "d" * 32, key_derivation_salt: "s" * 32}.freeze
  REAL_ENV = REAL.to_h { |name, value| [Keys::ENV_NAMES[name], value] }.freeze

  # --- where the keys come from -------------------------------------------

  test "credentials keys are used as they are" do
    resolution = Keys.resolve(credentials: REAL, env: {})

    assert_equal REAL, resolution.keys
    refute resolution.public?
  end

  test "credentials win over env vars" do
    env = REAL_ENV.transform_values { |value| value.upcase }
    assert_equal REAL, Keys.resolve(credentials: REAL, env:).keys
  end

  test "env vars are used when credentials have no keys" do
    resolution = Keys.resolve(credentials: nil, env: REAL_ENV)

    assert_equal REAL, resolution.keys
    refute resolution.public?
  end

  test "each key falls back to the public key on its own" do
    resolution = Keys.resolve(credentials: REAL.except(:key_derivation_salt), env: {})

    assert_equal Keys::PUBLIC_KEYS[:key_derivation_salt], resolution.keys[:key_derivation_salt]
    assert_equal [:key_derivation_salt], resolution.missing
    assert resolution.public?
  end

  test "nothing configured means the public keys" do
    resolution = Keys.resolve(credentials: {}, env: {})

    assert_equal Keys::PUBLIC_KEYS, resolution.keys
    assert_equal Keys::PUBLIC_KEYS.keys, resolution.missing
  end

  test "a copy of a public key counts as missing" do
    resolution = Keys.resolve(credentials: {}, env: REAL_ENV.merge("AR_ENCRYPTION_PRIMARY_KEY" => Keys::PUBLIC_KEYS[:primary_key]))

    assert_equal [:primary_key], resolution.missing
  end

  test "a rotated primary key list that still holds the public key counts as missing" do
    resolution = Keys.resolve(credentials: REAL.merge(primary_key: ["n" * 32, Keys::PUBLIC_KEYS[:primary_key]]), env: {})

    assert_equal [:primary_key], resolution.missing
  end

  # --- when the boot check runs ------------------------------------------

  test "the check runs in production and other deployed environments" do
    assert Keys.check_needed?(rails_env: "production", env: {}, generators_loaded: nil)
    assert Keys.check_needed?(rails_env: "staging", env: {}, generators_loaded: nil)
  end

  test "development and test keep the public keys" do
    refute Keys.check_needed?(rails_env: "development", env: {}, generators_loaded: nil)
    refute Keys.check_needed?(rails_env: "test", env: {}, generators_loaded: nil)
  end

  test "the docker asset build skips the check" do
    refute Keys.check_needed?(rails_env: "production", env: {"SECRET_KEY_BASE_DUMMY" => "1"}, generators_loaded: nil)
  end

  test "generators skip the check" do
    refute Keys.check_needed?(rails_env: "production", env: {}, generators_loaded: "constant")
  end

  # --- what production does without real keys --------------------------

  test "real keys boot without looking at the database" do
    data_state = -> { flunk "should not query" }
    assert_equal :real_keys, Keys.verify!(Keys.resolve(credentials: REAL, env: {}), env: {}, data_state:)
  end

  test "a fresh database refuses to boot and says how to fix it" do
    error = assert_raises(Keys::MissingKeys) { verify_public(:none) }

    assert_match "AR_ENCRYPTION_PRIMARY_KEY, AR_ENCRYPTION_DETERMINISTIC_KEY, AR_ENCRYPTION_KEY_DERIVATION_SALT", error.message
    assert_match "bin/rails db:encryption:init", error.message
    assert_match "active_record_encryption:", error.message
  end

  test "only the missing keys are named" do
    resolution = Keys.resolve(credentials: REAL.except(:deterministic_key), env: {})
    error = assert_raises(Keys::MissingKeys) { Keys.verify!(resolution, env: {}, data_state: -> { :none }) }

    assert_match "Missing: AR_ENCRYPTION_DETERMINISTIC_KEY.", error.message
  end

  test "ALLOW_PUBLIC_ENCRYPTION_KEYS lets an empty database boot, with a warning" do
    log = capture_log do
      assert_equal :allowed_public_keys, verify_public(:none, env: {"ALLOW_PUBLIC_ENCRYPTION_KEYS" => "1"})
    end
    assert_match "ALLOW_PUBLIC_ENCRYPTION_KEYS=1", log
  end

  test "a database already encrypted with the public keys boots and warns" do
    log = capture_log { assert_equal :legacy_public_keys, verify_public(:public_keys) }

    assert_match "ERROR", log
    assert_match "encrypted with the public development keys", log
    assert_match "kamal app stop", log
  end

  test "the legacy warning is sent to Sentry when Sentry is on" do
    reported = []
    sentry = Sentry.singleton_class
    saved = %i[initialized? capture_message].index_with { |name| Sentry.method(name) }
    sentry.define_method(:initialized?) { true }
    sentry.define_method(:capture_message) { |message, **options| reported << [message, options] }
    begin
      capture_log { verify_public(:public_keys) }
    ensure
      saved.each { |name, original| sentry.define_method(name, original) }
    end

    assert_equal 1, reported.size
    assert_equal({level: :warning}, reported.first.last)
  end

  test "data the configured keys cannot decrypt refuses to boot, even when allowed" do
    error = assert_raises(Keys::MissingKeys) { verify_public(:undecryptable, env: {"ALLOW_PUBLIC_ENCRYPTION_KEYS" => "1"}) }
    assert_match "cannot decrypt", error.message
  end

  # --- reading the database's state --------------------------------------
  # The test environment runs on the public keys, like a legacy install.

  test "an empty database has no encrypted data" do
    assert_equal :none, Keys.encrypted_data_state
  end

  test "plaintext rows are not encrypted data" do
    subscriber = create(:subscriber)
    Subscriber.where(id: subscriber.id).update_all(["email = ?", "plain@example.com"])

    assert_equal :none, Keys.encrypted_data_state
  end

  test "rows written with the public keys are found" do
    create(:subscriber)
    assert_equal :public_keys, Keys.encrypted_data_state
  end

  test "rows written with other keys are undecryptable" do
    subscriber = create(:subscriber, email: "other@example.com")
    with_keys(REAL) { subscriber.encrypt }

    assert_equal :undecryptable, Keys.encrypted_data_state
  end

  # --- the shipped initializer --------------------------------------------

  test "the test environment boots on the public keys" do
    config = ActiveRecord::Encryption.config
    assert_equal Keys::PUBLIC_KEYS[:primary_key], config.primary_key
    assert_equal Keys::PUBLIC_KEYS[:deterministic_key], config.deterministic_key
    assert_equal Keys::PUBLIC_KEYS[:key_derivation_salt], config.key_derivation_salt
  end

  private

  def capture_log
    output = StringIO.new
    saved = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(output).tap { |logger| logger.formatter = ::Logger::Formatter.new }
    yield
    output.string
  ensure
    Rails.logger = saved
  end

  def verify_public(state, env: {})
    Keys.verify!(Keys.resolve(credentials: {}, env: {}), env:, data_state: -> { state })
  end
end
