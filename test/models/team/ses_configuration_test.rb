require "test_helper"

class Team::SesConfigurationTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @config = @team.build_ses_configuration(region: "us-east-1", status: "unconfigured")
  end

  test "accepts a valid unsubscribe_host" do
    @config.unsubscribe_host = "email.example.com"
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "accepts a blank unsubscribe_host" do
    @config.unsubscribe_host = ""
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "accepts a nil unsubscribe_host" do
    @config.unsubscribe_host = nil
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "rejects an unsubscribe_host with whitespace or punctuation" do
    @config.unsubscribe_host = "not a host!"
    refute @config.valid?
    assert_includes @config.errors.full_messages.to_sentence.downcase, "unsubscribe host"
  end

  test "rejects an unsubscribe_host longer than 253 characters" do
    @config.unsubscribe_host = ("a" * 254)
    refute @config.valid?
  end

  test "resolved_unsubscribe_host returns the configured host when present" do
    @config.unsubscribe_host = "email.example.com"
    assert_equal "email.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  test "resolved_unsubscribe_host falls back to default when blank" do
    @config.unsubscribe_host = ""
    assert_equal "app.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  test "resolved_unsubscribe_host falls back to default when nil" do
    @config.unsubscribe_host = nil
    assert_equal "app.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  test "a new key, region or set name needs a new configuration set check" do
    @config.update!(encrypted_access_key_id: "AKIA1", encrypted_secret_access_key: "s1")

    {
      encrypted_access_key_id: "AKIA2",
      encrypted_secret_access_key: "s2",
      region: "eu-west-1",
      configuration_set_name: "newsletters"
    }.each do |attribute, value|
      @config.update_column(:configuration_set_checked_at, Time.current)
      @config.update!(attribute => value)
      assert_nil @config.reload.configuration_set_checked_at, "#{attribute} changed"
    end
  end

  test "other changes keep the configuration set check" do
    @config.update!(encrypted_access_key_id: "AKIA1", encrypted_secret_access_key: "s1")
    @config.update_column(:configuration_set_checked_at, Time.current)

    @config.reload.update!(encrypted_access_key_id: "AKIA1", status: "verified", quota_sent_last_24h: 5)

    assert @config.reload.configuration_set_checked_at?
  end
end
