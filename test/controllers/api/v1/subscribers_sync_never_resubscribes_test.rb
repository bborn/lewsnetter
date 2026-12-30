require "controllers/api/v1/test"

# A source app sends `subscribed: true` for everybody, again and again. That
# must not undo what a person, or the team, decided here (issue #300).
class Api::V1::SubscribersSyncNeverResubscribesTest < Api::V1::Test
  test "the bulk endpoint leaves somebody who used the unsubscribe link unsubscribed" do
    bulk({external_id: "u-1", email: "reader@example.com", subscribed: true})
    reader = @team.subscribers.find_by!(external_id: "u-1")
    post "/unsubscribe/#{reader.to_signed_global_id(for: "unsubscribe")}"
    refute reader.reload[:subscribed]

    bulk({external_id: "u-1", email: "reader@example.com", name: "New Name", subscribed: true, attributes: {plan: "pro"}},
      {external_id: "u-2", email: "other@example.com", subscribed: true})

    assert_response :success
    assert_equal({"processed" => 2, "created" => 1, "updated" => 1, "left_unsubscribed" => 1, "errors" => []}, response.parsed_body)
    refute reader.reload[:subscribed]
    assert reader.unsubscribed_at
    assert_equal ["New Name", {"plan" => "pro"}], [reader.name, reader.custom_attributes]
  end

  test "a create with a known external_id leaves them unsubscribed, and says so" do
    reader = subscriber(external_id: "u-1", unsubscribed_at: 1.day.ago)

    post "/api/v1/teams/#{@team.id}/subscribers", params: {access_token: access_token,
                                                           subscriber: {external_id: "u-1", email: reader.email, name: "New Name", subscribed: true}}

    assert_response :success
    assert_equal [false, "New Name"], response.parsed_body.values_at("subscribed", "name")
    refute reader.reload[:subscribed]
  end

  test "nor after a complaint or a permanent bounce" do
    subscriber(external_id: "complained", complained_at: 1.day.ago)
    subscriber(external_id: "bounced", bounced_at: 1.day.ago)

    bulk({external_id: "complained", subscribed: true}, {external_id: "bounced", subscribed: true})

    assert_equal 2, response.parsed_body["left_unsubscribed"]
    assert_equal [false, false], @team.subscribers.where(external_id: %w[complained bounced]).pluck(:subscribed)
  end

  test "the team can resubscribe one person, and the next sync leaves that alone" do
    reader = subscriber(external_id: "u-1", unsubscribed_at: 1.day.ago)

    patch "/api/v1/subscribers/#{reader.id}", params: {access_token: access_token, subscriber: {subscribed: true}}
    assert_response :success
    assert reader.reload[:subscribed]
    assert_nil reader.unsubscribed_at

    bulk({external_id: "u-1", subscribed: true})
    assert_equal 0, response.parsed_body["left_unsubscribed"]
    assert reader.reload[:subscribed]
  end

  test "somebody taken off with a PATCH stays off" do
    reader = subscriber(external_id: "u-1", subscribed: true)
    patch "/api/v1/subscribers/#{reader.id}", params: {access_token: access_token, subscriber: {subscribed: false}}

    bulk({external_id: "u-1", subscribed: true})

    assert_equal 1, response.parsed_body["left_unsubscribed"]
    refute reader.reload[:subscribed]
  end

  private

  def subscriber(**attributes)
    @team.subscribers.create!(email: "#{attributes[:external_id]}@example.com", subscribed: false, **attributes)
  end

  def bulk(*rows)
    post "/api/v1/teams/#{@team.id}/subscribers/bulk", params: rows.map(&:to_json).join("\n"),
      headers: {"CONTENT_TYPE" => "application/x-ndjson", "Authorization" => "Bearer #{access_token}"}
  end
end
