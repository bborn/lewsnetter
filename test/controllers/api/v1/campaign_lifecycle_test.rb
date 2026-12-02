require "controllers/api/v1/test"

class Api::V1::CampaignLifecycleTest < Api::V1::Test
  setup do
    @campaign = @team.campaigns.create!(subject: "Broadcast", body_markdown: "Hi", status: "sent")
  end

  test "a completed campaign cannot be changed back to draft through the API" do
    update_status("draft")
    assert_response :unprocessable_entity
    assert_equal "sent", @campaign.reload.status
  end

  test "a failed campaign can still be redrafted explicitly through the API" do
    @campaign = @team.campaigns.create!(subject: "Failed broadcast", body_markdown: "Hi", status: "failed")

    update_status("draft")
    assert_response :success
    assert_equal "draft", @campaign.reload.status
  end

  test "editing a failed campaign without a status leaves it failed" do
    campaign = @team.campaigns.create!(subject: "Failed broadcast", body_markdown: "Hi", status: "failed")

    patch "/api/v1/campaigns/#{campaign.id}",
      params: {campaign: {subject: "Updated subject"}},
      headers: {"Authorization" => "Bearer #{access_token}"},
      as: :json

    assert_response :success
    assert_equal ["Updated subject", "failed"], campaign.reload.values_at(:subject, :status)
  end

  # Scheduling over the API would skip the all-subscribers confirmation
  # campaigns_schedule enforces, so status writes other than "draft" are
  # ignored.
  test "a campaign can't be scheduled or sent by setting status through the API" do
    @campaign = @team.campaigns.create!(subject: "Draft", body_markdown: "Hi", status: "draft")

    %w[scheduled sending sent].each do |status|
      update_status(status)
      assert_response :success
      assert_equal "draft", @campaign.reload.status, status
    end
  end

  test "a sequence step's email can't be edited through the API" do
    step = create(:sequence, team: @team).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step copy")

    patch "/api/v1/campaigns/#{step.campaign_id}",
      params: {campaign: {body_markdown: "Changed"}},
      headers: {"Authorization" => "Bearer #{access_token}"},
      as: :json

    assert_response :unprocessable_entity
    assert_equal "Step copy", step.campaign.reload.body_markdown
  end

  private

  def update_status(status)
    patch "/api/v1/campaigns/#{@campaign.id}",
      params: {campaign: {status: status}},
      headers: {"Authorization" => "Bearer #{access_token}"},
      as: :json
  end
end
