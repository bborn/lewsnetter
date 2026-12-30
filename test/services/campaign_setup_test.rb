require "test_helper"
require "support/swaps_methods"

class CampaignSetupTest < ActiveSupport::TestCase
  include SwapsMethods

  setup do
    @team = create(:onboarded_user).current_team
    @campaign = @team.campaigns.create!(subject: "Bowls", body_blocks: EmailBlocks.starter)
    @markdown = @team.campaigns.create!(subject: "Notes", body_markdown: "Hi")
  end

  def routes = Rails.application.routes.url_helpers

  def left(campaign = @campaign, may: true) = CampaignSetup.new(campaign.reload, routes: routes, may: ->(*) { may })

  def live(&) = swapping(CampaignSendCheck, :pretend_sends_allowed?, -> { false }, &)

  test "lists what a new team still has to do, in order, and a test waits for the plan, SES and one confirmed sender" do
    live do
      assert_equal %i[ses verify address], left.steps.map(&:key)
      assert_equal %i[ses verify], left(@markdown).steps.map(&:key), "a Markdown email may hold its own address"

      @team.create_ses_configuration!(encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret", region: "us-east-1", status: "verified")
      assert_equal %i[verify address], left.steps.map(&:key)
      refute left.test?

      sender = @team.sender_addresses.create!(email: "ruth@example.com", verified: true, ses_status: "verified")
      assert_equal %i[sender address], left.steps.map(&:key)
      assert left.test?, "it comes from the one address there is"

      @campaign.update!(sender_address: sender)
      assert_equal %i[address], left.steps.map(&:key)
      assert left.test?

      @team.ses_configuration.update!(physical_postal_address: "1 Kiln Lane, Duluth, MN 55802")
      assert_empty left.steps
      assert_nil CampaignSendCheck.team_problem(@campaign.team), "the send agrees"
    end
  end

  test "a team without a subscription has to choose a plan" do
    swapping(@campaign.team, :sending_paid_for?, -> { false }) do
      setup = CampaignSetup.new(@campaign, routes: routes, may: ->(*) { true })
      assert_equal %i[plan verify address], setup.steps.map(&:key)
      refute setup.test?
      assert_equal routes.account_team_billing_subscriptions_path(@team), setup.steps.first.url
    end
  end

  test "someone who may not do it gets the words without a link" do
    assert_equal [nil], left(may: false).steps.map(&:url).uniq
    assert left.steps.all?(&:url)
  end
end
