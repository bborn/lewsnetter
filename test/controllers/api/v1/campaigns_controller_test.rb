require "controllers/api/v1/test"

class Api::V1::CampaignsControllerTest < Api::V1::Test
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
