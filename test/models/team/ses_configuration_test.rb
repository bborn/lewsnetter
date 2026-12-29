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

  test "remembers the link hosts it had, newest first, and forgets one it goes back to" do
    ["One.example.com", "two.example.com", "", "three.example.com", "one.example.com"].each { |host| @config.update!(unsubscribe_host: host) }
    assert_equal %w[three.example.com two.example.com], @config.reload.former_unsubscribe_hosts
    assert Team::SesConfiguration.with_link_host("TWO.example.com").exists?
    refute Team::SesConfiguration.with_link_host("wo.example.com").exists?
    @config.update!(region: "us-west-2")
    assert_equal 2, @config.former_unsubscribe_hosts.size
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
end
