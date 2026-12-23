require "controllers/api/v1/test"

# The API create and the NDJSON bulk endpoint (what the lewsnetter-rails gem
# calls) must not create a subscribed row for an address the person already
# unsubscribed from on this team (issue #296).
class Api::V1::SubscribersUnsubscribeSticksTest < Api::V1::Test
  setup do
    @team.subscribers.create!(email: "jane@example.com", external_id: "csv-row", subscribed: false, unsubscribed_at: 1.day.ago)
  end

  test "create with a new external_id starts unsubscribed" do
    post "/api/v1/teams/#{@team.id}/subscribers", params: {
      access_token: access_token,
      subscriber: {email: "Jane@Example.com", external_id: "app-1", subscribed: true}
    }
    assert_response :created

    assert_equal false, response.parsed_body["subscribed"]
    assert_not @team.subscribers.find_by(external_id: "app-1")[:subscribed]
  end

  test "bulk sync with a new external_id starts unsubscribed" do
    post "/api/v1/teams/#{@team.id}/subscribers/bulk",
      params: {external_id: "app-1", email: "jane@example.com", subscribed: true}.to_json + "\n",
      headers: {"CONTENT_TYPE" => "application/x-ndjson", "Authorization" => "Bearer #{access_token}"}
    assert_response :success

    assert_equal 1, response.parsed_body["created"]
    assert_not @team.subscribers.find_by(external_id: "app-1")[:subscribed]
  end

  test "bulk sync for a new address starts subscribed" do
    post "/api/v1/teams/#{@team.id}/subscribers/bulk",
      params: {external_id: "app-2", email: "sam@example.com", subscribed: true}.to_json + "\n",
      headers: {"CONTENT_TYPE" => "application/x-ndjson", "Authorization" => "Bearer #{access_token}"}

    assert @team.subscribers.find_by(external_id: "app-2")[:subscribed]
  end
end
