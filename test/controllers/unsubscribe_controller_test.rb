require "test_helper"

class UnsubscribeControllerTest < ActionDispatch::IntegrationTest
  setup do
    @team = create(:team)
    @subscriber = @team.subscribers.create!(
      email: "u@example.com", external_id: "u-1", subscribed: true
    )
  end

  test "GET with signed token unsubscribes" do
    token = @subscriber.to_signed_global_id(for: "unsubscribe").to_s
    get "/unsubscribe/#{token}"
    assert_response :success
    assert_not @subscriber.reload.subscribed
    assert_not_nil @subscriber.unsubscribed_at
  end

  test "POST with signed token unsubscribes (one-click)" do
    token = @subscriber.to_signed_global_id(for: "unsubscribe").to_s
    post "/unsubscribe/#{token}"
    assert_response :success
    assert_not @subscriber.reload.subscribed
  end

  # #296: a person can be several rows sharing one address (an import by email
  # plus a sync by external_id). Unsubscribing through one row's link must stop
  # mail to all of them, the same way bounces and complaints do.
  test "unsubscribes every row in the team with the same address" do
    twin = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    other_team_row = create(:team).subscribers.create!(email: "u@example.com", subscribed: true)

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert_not @subscriber.reload.subscribed
    assert_not twin.reload.subscribed
    assert_not_nil twin.unsubscribed_at
    assert other_team_row.reload.subscribed, "another team's row must not change"
  end

  test "invalid token renders the invalid-link page (200) and does not mutate any subscriber" do
    get "/unsubscribe/not-a-real-token"
    assert_response :success
    assert_match(/invalid or expired/i, response.body)
    assert @subscriber.reload.subscribed
  end

  # C1 regression — `Subscriber.find_by(id: token)` used to let any
  # unauthenticated attacker iterate /unsubscribe/1, /unsubscribe/2, ...
  # and mass-unsubscribe every team's subscribers. The signed token MUST be
  # the only credential the endpoint will honor.
  test "bare integer ID in :token slot does NOT unsubscribe and renders the invalid page" do
    [@subscriber.id.to_s, "1", "2", "999999"].each do |raw_id|
      get "/unsubscribe/#{raw_id}"
      assert_response :success
      assert_match(/invalid or expired/i, response.body)
    end
    assert @subscriber.reload.subscribed, "subscriber must not be flipped by an integer-id probe"
    assert_nil @subscriber.unsubscribed_at, "unsubscribed_at must not be stamped by an integer-id probe"
  end

  test "POST with bare integer ID (one-click probe) does NOT unsubscribe" do
    post "/unsubscribe/#{@subscriber.id}"
    assert_response :success
    assert @subscriber.reload.subscribed
    assert_nil @subscriber.unsubscribed_at
  end

  test "re-subscribe link goes to the Reply-To of the sender the subscriber last heard from" do
    create(:sender_address, team: @team, email: "first@acme.test", verified: true)
    older = create(:sender_address, team: @team, email: "old@acme.test", verified: true)
    latest = create(:sender_address, team: @team, email: "news@acme.test", reply_to: "hello@acme.test", verified: true)
    [older, latest].each_with_index do |sender, i|
      campaign = create(:campaign, team: @team, sender_address: sender)
      Delivery.create!(campaign: campaign, subscriber: @subscriber, status: "sent", created_at: i.hours.from_now)
    end

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert_select "a[href^='mailto:hello@acme.test?']", text: /Re-subscribe/
  end

  test "re-subscribe link falls back to a verified team sender when nothing was delivered" do
    create(:sender_address, team: @team, email: "pending@acme.test", verified: false)
    create(:sender_address, team: @team, email: "news@acme.test", verified: true)

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_select "a[href^='mailto:news@acme.test?']", text: /Re-subscribe/
  end

  test "no re-subscribe link when the team has no sender, and another team's sender is never used" do
    other = create(:team)
    create(:sender_address, team: other, email: "other@elsewhere.test", verified: true)

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert_select "a[href^='mailto:']", count: 0
    assert_no_match(/other@elsewhere\.test/, response.body)
  end

  test "invalid-link page offers the instance abuse address only when one is configured" do
    original = ENV["LEWSNETTER_ABUSE_EMAIL"]
    ENV["LEWSNETTER_ABUSE_EMAIL"] = "abuse@ops.test"
    get "/unsubscribe/not-a-real-token"
    assert_select "a[href^='mailto:abuse@ops.test?']", text: "abuse@ops.test"

    ENV.delete("LEWSNETTER_ABUSE_EMAIL")
    get "/unsubscribe/not-a-real-token"
    assert_select "a[href^='mailto:']", count: 0
    assert_match(/Reply to your most recent email and we.ll remove you manually\./, response.body)
  ensure
    ENV["LEWSNETTER_ABUSE_EMAIL"] = original
  end
end
