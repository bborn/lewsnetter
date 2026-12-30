# frozen_string_literal: true

require "test_helper"
require_relative "../support/encryption_keys_helper"

# The test environment runs on the public keys, so rows created here are what
# a legacy install holds. The task then runs with new keys and a new salt.
class EncryptionRotationTaskTest < ActiveSupport::TestCase
  include EncryptionKeysHelper

  NEW_KEYS = {primary_key: "n" * 32, deterministic_key: "m" * 32, key_derivation_salt: "t" * 32}.freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("encryption:rotate_from_public_keys")
    @task = Rake::Task["encryption:rotate_from_public_keys"]
    @task.reenable

    @team = create(:team)
    @subscriber = create(:subscriber, team: @team, email: "reader@example.com")
    @suppression = Suppression.create!(team: @team, email: "bounced@example.com", reason: "hard_bounce")
    @ses = @team.create_ses_configuration!(region: "us-east-1", status: "verified",
      encrypted_access_key_id: "AKIAEXAMPLE", encrypted_secret_access_key: "secret/value")
    @ai_key = AI::Key.create!(team: @team, api_key: "sk-ant-api03-example-key", saved_at: Time.current)
    @plain = create(:subscriber, team: @team)
    Subscriber.where(id: @plain.id).update_all(["email = ?", "legacy-plain@example.com"])
  end

  test "rotates every encrypted column onto the new keys, and lookups by email still work" do
    raw_before = raw_email(@subscriber)

    with_keys(NEW_KEYS) do
      # Before rotating, the new keys cannot read the old rows.
      assert_nil Subscriber.find_by(email: "reader@example.com")

      output, = capture_io { @task.invoke }
      assert_match "Subscriber#email: 1 rotated, 0 already current, 0 unreadable", output
      assert_match "Suppression#email: 1 rotated", output
      assert_match "Team::SesConfiguration#encrypted_secret_access_key: 1 rotated", output

      refute_equal raw_before, raw_email(@subscriber)
      assert_equal @subscriber, Subscriber.find_by(email: "reader@example.com")
      assert_equal [@subscriber], Subscriber.where(team: @team).with_email("Reader@Example.com").to_a
      assert_equal @suppression, Suppression.find_by(email: "bounced@example.com")

      assert_match "AI::Key#api_key: 1 rotated", output
      assert_equal "sk-ant-api03-example-key", AI::Key.find(@ai_key.id).api_key

      ses = Team::SesConfiguration.find(@ses.id)
      assert_equal "AKIAEXAMPLE", ses.encrypted_access_key_id
      assert_equal "secret/value", ses.encrypted_secret_access_key

      # Plaintext rows are left for subscribers:encrypt_at_rest.
      assert_equal "legacy-plain@example.com", raw_email(@plain)

      # New writes and old rows now use the same ciphertext.
      assert_equal Subscriber.type_for_attribute(:email).serialize("reader@example.com"), raw_email(@subscriber)
    end

    # The public keys can no longer read anything.
    refute ActiveRecordEncryptionKeys.decryptable?(raw_email(@subscriber), Subscriber.type_for_attribute(:email).key_provider)
  end

  test "an install that mixed real keys with a public one is rotated too" do
    # Before the key check each key fell back on its own: here a real primary
    # key and salt with the public deterministic key.
    mixed = NEW_KEYS.merge(deterministic_key: ActiveRecordEncryptionKeys::PUBLIC_KEYS[:deterministic_key])
    subscriber = ses = nil
    with_keys(mixed) do
      team = create(:team)
      subscriber = create(:subscriber, team:, email: "mixed@example.com")
      ses = team.create_ses_configuration!(region: "us-east-1", status: "verified", encrypted_access_key_id: "AKIAMIXED")
    end

    with_keys(NEW_KEYS) do
      assert ActiveRecordEncryptionKeys::Rotation.pending?
      output, = capture_io { @task.invoke }
      assert_match "Subscriber#email: 2 rotated", output

      assert_equal subscriber, Subscriber.find_by(email: "mixed@example.com")
      assert_equal "AKIAMIXED", Team::SesConfiguration.find(ses.id).encrypted_access_key_id
    end
  end

  test "running it twice changes nothing the second time" do
    with_keys(NEW_KEYS) do
      capture_io { @task.invoke }
      after_first = raw_email(@subscriber)

      @task.reenable
      output, = capture_io { @task.invoke }

      assert_match "Subscriber#email: 0 rotated, 1 already current, 0 unreadable", output
      assert_equal after_first, raw_email(@subscriber)
    end
  end

  test "values neither key set can read are reported and left alone" do
    with_keys(primary_key: "x" * 32, deterministic_key: "y" * 32, key_derivation_salt: "z" * 32) { @subscriber.encrypt }
    unreadable = raw_email(@subscriber)

    with_keys(NEW_KEYS) do
      error = assert_raises(SystemExit) { capture_io { @task.invoke } }
      refute error.success?
    end
    assert_equal unreadable, raw_email(@subscriber)
  end

  test "refuses to run while the public keys are still configured" do
    assert_raises(ActiveRecordEncryptionKeys::MissingKeys) { @task.invoke }
  end

  test "the boot task rotates when data under the public keys remains, and is a no-op after" do
    boot_task = Rake::Task["encryption:rotate_from_public_keys_if_pending"]

    with_keys(NEW_KEYS) do
      assert ActiveRecordEncryptionKeys::Rotation.pending?

      boot_task.reenable
      output, = capture_io { boot_task.invoke }
      assert_match "Subscriber#email: 1 rotated", output
      refute ActiveRecordEncryptionKeys::Rotation.pending?

      boot_task.reenable
      output, = capture_io { boot_task.invoke }
      assert_empty output
    end
  end

  test "a run that stopped part way is still pending" do
    with_keys(NEW_KEYS) { capture_io { @task.invoke } }
    # The run goes from the highest id down, so a stopped run leaves the
    # lowest ids on the public keys.
    on_public_keys = Subscriber.type_for_attribute(:email).serialize("reader@example.com")
    Subscriber.where(id: @subscriber.id).update_all(["email = ?", on_public_keys])

    with_keys(NEW_KEYS) { assert ActiveRecordEncryptionKeys::Rotation.pending? }
  end

  test "nothing is pending while the public keys are configured, or with no encrypted data" do
    refute ActiveRecordEncryptionKeys::Rotation.pending?

    [Subscriber, Suppression, Team::SesConfiguration, AI::Key].each(&:delete_all)
    with_keys(NEW_KEYS) { refute ActiveRecordEncryptionKeys::Rotation.pending? }
  end

  test "the boot task reports unreadable values without stopping the boot" do
    with_keys(primary_key: "x" * 32, deterministic_key: "y" * 32, key_derivation_salt: "z" * 32) { @subscriber.encrypt }
    boot_task = Rake::Task["encryption:rotate_from_public_keys_if_pending"]
    boot_task.reenable

    with_keys(NEW_KEYS) do
      output, = capture_io { boot_task.invoke }
      assert_match "Subscriber#email: 0 rotated, 0 already current, 1 unreadable", output
    end
  end

  private

  def raw_email(subscriber)
    Subscriber.connection.select_value("SELECT email FROM subscribers WHERE id = #{subscriber.id.to_i}")
  end
end
