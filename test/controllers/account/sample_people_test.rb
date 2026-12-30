require "test_helper"

class Account::SamplePeopleTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    user = create(:onboarded_user)
    sign_in user
    @team = user.current_team
    Teams::SampleDataSeeder.new(@team).send(:seed_subscribers)
    @campaign = @team.campaigns.create!(subject: "News", status: "draft", plain_text_only: true,
      body_markdown: "Hello#{EMAIL_FOOTER}", sender_address: create(:sender_address, team: @team))
  end

  test "the list and the campaign say who the samples are, once" do
    everyone = "Alice Demo, Bob Demo, Carol Demo, Dave Demo, and Eve Demo are samples to try things with. We never email them or count them as subscribers."
    [account_team_subscribers_path(@team), account_campaign_path(@campaign)].each do |page|
      get page
      assert_select "[data-note=samples]", count: 1, text: everyone
    end
    assert_select "button[disabled]", /Send to 0 subscribers/
  end

  test "a segment names only the ones in it" do
    @campaign.update!(segment: @team.segments.create!(name: "Bobs", predicate: "subscribers.name = 'Bob Demo'"))
    [account_campaign_path(@campaign), account_segment_path(@campaign.segment)].each do |page|
      get page
      assert_select "[data-note=samples]", count: 1, text: "Bob Demo is a sample to try things with. We never email this person or count them as a subscriber."
    end
    assert_select ".segment-show-audience-count", /\A\s*0\s+subscribers match/
  end

  test "a team that removed them reads nothing about them" do
    @team.subscribers.samples.destroy_all
    @team.subscribers.create!(email: "ann@example.com")
    [account_team_subscribers_path(@team), account_campaign_path(@campaign)].each do |page|
      get page
      assert_response :success
      assert_select "[data-note=samples]", count: 0
    end
  end
end
