# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

class EmailChannelTest < ActionCable::Channel::TestCase
  include BlockEmailTools

  setup { @campaign = draft }

  test "someone who may change the email hears of an agent's edit" do
    stub_connection current_user: @user
    subscribe campaign_id: @campaign.id
    assert subscription.confirmed?

    call(Mcp::Tools::Emails::Edit, id: @campaign.id, label: "New subject", revision: revision(@campaign), ops: [{op: "meta", patch: {subject: "New"}}])
    heard = JSON.parse(broadcasts(EmailChannel.broadcasting_for(EmailChannel.stream_key(@campaign))).sole)
    assert_equal({"type" => "changed", "revision" => revision(@campaign), "label" => "New subject", "turn" => nil}, heard)
  end

  test "nobody else can listen" do
    outsider = create(:onboarded_user)
    viewer = member
    viewer.memberships.find_by(team: @team).update!(role_ids: [])
    [outsider, viewer].each do |user|
      stub_connection current_user: user
      subscribe campaign_id: @campaign.id
      assert subscription.rejected?
    end

    stub_connection current_user: @user
    subscribe campaign_id: 0
    assert subscription.rejected?
    subscribe campaign_id: @team.campaigns.create!(subject: "Plain", body_markdown: "Hi").id
    assert subscription.rejected?
    @team.update!(email_builder_enabled: false)
    subscribe campaign_id: @campaign.id
    assert subscription.confirmed?, "the switch is only about new emails"
  end
end
