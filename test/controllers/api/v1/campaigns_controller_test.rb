require "controllers/api/v1/test"

class Api::V1::CampaignsControllerTest < Api::V1::Test
  test "destroy reports a blocked sequence campaign" do
    step = create(:sequence, team: @team).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step")

    assert_no_difference "Campaign.count" do
      delete "/api/v1/campaigns/#{step.campaign_id}", params: {access_token: access_token}, as: :json
    end

    assert_response :unprocessable_entity
    assert_match(/remove the step instead/, response.parsed_body.fetch("base").first)
    assert step.reload.campaign
  end

  test "destroy removes a draft campaign" do
    campaign = create(:campaign, team: @team)
    assert_difference "Campaign.count", -1 do
      delete "/api/v1/campaigns/#{campaign.id}", params: {access_token: access_token}, as: :json
    end
    assert_response :no_content
  end

  test "campaign pages and cursors exclude sequence campaigns" do
    create(:campaign, team: @team, status: "sequence")
    page_size = Pagy::DEFAULT.fetch(:limit)
    campaigns = create_list(:campaign, page_size + 1, team: @team)
    create(:campaign, team: @team, status: "sequence")
    index_path = "/api/v1/teams/#{@team.to_param}/campaigns"
    headers = {"Authorization" => "Bearer #{access_token}"}

    get index_path, headers: headers

    assert_response :ok
    assert_equal campaigns.first(page_size).map(&:id), response.parsed_body.pluck("id")
    cursor = response.headers["Pagination-Next"]
    assert_equal campaigns[page_size - 1].id.to_s, cursor.to_s

    get index_path, params: {after: cursor}, headers: headers

    assert_response :ok
    assert_equal [campaigns.last.id], response.parsed_body.pluck("id")
    assert_nil response.headers["Pagination-Next"]
  end
end
