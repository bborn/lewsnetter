require "test_helper"

# The setup wizard's "wired up" test email, the fourth send path alongside
# campaigns, sequence steps and campaign test sends (all via SesSender).
class Ses::TestSenderTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "success")
  end

  def sent_params
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    client.stub_responses(:send_email, message_id: "msg-1")
    original = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team| client }
    begin
      result = Ses::TestSender.new(team: @team, sender_address: @sender, to_email: "me@example.com").call
      assert result.ok?
    ensure
      Ses::ClientFor.define_singleton_method(:call, original)
    end
    client.api_requests.find { |r| r[:operation_name] == :send_email }[:params]
  end

  test "quotes the sender display name in the From address" do
    @sender.update!(name: "June \"J\" \\ Team\r\nNews")
    assert_equal "\"June \\\"J\\\" \\\\ Team News\" <#{@sender.email}>", sent_params[:from_email_address]
  end

  test "uses the bare email when the sender has no display name" do
    @sender.update!(name: " ")
    assert_equal @sender.email, sent_params[:from_email_address]
  end

  test "sets Reply-To when the sender address has one" do
    @sender.update!(reply_to: "support@example.com")
    assert_equal ["support@example.com"], sent_params[:reply_to_addresses]
  end

  test "omits Reply-To when the sender address has none" do
    refute sent_params.key?(:reply_to_addresses)
  end

  test "sends through the team's own configuration set" do
    @team.create_ses_configuration!(region: "us-east-1", configuration_set_name: "team-newsletters")
    assert_equal "team-newsletters", sent_params[:configuration_set_name]
  end
end
