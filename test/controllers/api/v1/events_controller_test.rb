require "controllers/api/v1/test"

class Api::V1::EventsControllerTest < Api::V1::Test
  test "create under a subscriber records the event on the subscriber's team" do
    subscriber = @team.subscribers.create!(email: "nested@example.test", external_id: "nested")

    assert_difference -> { subscriber.events.count }, 1 do
      post "/api/v1/subscribers/#{subscriber.to_param}/events",
        params: {event: {name: "trial_started", occurred_at: "2026-11-20T10:00:00Z", properties: {plan: "pro"}}}.to_json,
        headers: {"CONTENT_TYPE" => "application/json", "Authorization" => "Bearer #{access_token}"}
    end

    assert_response :created
    event = subscriber.events.last
    assert_equal @team, event.team
    assert_equal({"plan" => "pro"}, event.properties)
  end

  test "create under another team's subscriber is refused, even for a member of both teams" do
    other_team = create(:team)
    create(:membership, user: @user, team: other_team)
    subscriber = other_team.subscribers.create!(email: "other@example.test", external_id: "other")

    assert_no_difference -> { Event.count } do
      post "/api/v1/subscribers/#{subscriber.to_param}/events",
        params: {event: {name: "trial_started", occurred_at: "2026-11-20T10:00:00Z"}}.to_json,
        headers: {"CONTENT_TYPE" => "application/json", "Authorization" => "Bearer #{access_token}"}
    end
    assert_response :not_found
  end

  test "track with auto_create creates the subscriber and the event" do
    assert_difference -> { @team.subscribers.count } => 1, -> { @team.events.count } => 1 do
      track(external_id: "new-reader", email: "new@example.test", name: "New Reader", auto_create: true, event_name: "signed_up")
    end

    assert_response :created
    subscriber = @team.subscribers.find_by!(external_id: "new-reader")
    assert_equal ["new@example.test", "New Reader", ["signed_up"]],
      [subscriber.email, subscriber.name, subscriber.events.map(&:name)]
  end

  test "track with auto_create keeps no subscriber when the event is rejected" do
    {
      "no event name" => {},
      "unreadable occurred_at" => {event_name: "signed_up", occurred_at: "not a date"}
    }.each do |label, event|
      assert_no_difference [-> { @team.subscribers.count }, -> { @team.events.count }], label do
        track(external_id: "new-reader", email: "new@example.test", auto_create: true, **event)
      end
      assert_response :unprocessable_entity, label
    end
  end

  test "a rejected event leaves an existing subscriber alone" do
    subscriber = @team.subscribers.create!(external_id: "reader", email: "reader@example.test")

    track(external_id: "reader", email: "changed@example.test", auto_create: true)

    assert_response :unprocessable_entity
    assert_equal "reader@example.test", subscriber.reload.email
  end

  test "track without auto_create or an email creates nobody" do
    [{}, {auto_create: true}, {email: "new@example.test"}].each do |params|
      assert_no_difference [-> { @team.subscribers.count }, -> { @team.events.count }] do
        track(external_id: "unknown", event_name: "signed_up", **params)
      end
      assert_response :not_found
    end
  end

  test "track reads a form-encoded auto_create as a boolean" do
    %w[false 0].each do |value|
      assert_no_difference -> { @team.subscribers.count }, value do
        post "/api/v1/teams/#{@team.id}/events/track",
          params: {external_id: "form-reader", email: "form@example.test", event_name: "signed_up", auto_create: value},
          headers: {"Authorization" => "Bearer #{access_token}"}
      end
      assert_response :not_found, value
    end

    assert_difference -> { @team.subscribers.count }, 1 do
      post "/api/v1/teams/#{@team.id}/events/track",
        params: {external_id: "form-reader", email: "form@example.test", event_name: "signed_up", auto_create: "true"},
        headers: {"Authorization" => "Bearer #{access_token}"}
    end
    assert_response :created
  end

  private

  def track(**params)
    post "/api/v1/teams/#{@team.id}/events/track", params: params.to_json,
      headers: {"CONTENT_TYPE" => "application/json", "Authorization" => "Bearer #{access_token}"}
  end
end
