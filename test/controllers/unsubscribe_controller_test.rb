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

  test "a link still works years later, from the page and from one-click" do
    path = URI(UnsubscribeUrlHelper.url_for(subscriber: @subscriber)).path
    travel 5.years do
      [:get, :post].each do |verb|
        @subscriber.update_columns(subscribed: true)
        send(verb, path)
        assert_not @subscriber.reload.subscribed, verb
      end
    end
  end

  test "a link sent with the old 30-day expiry works after it has run out" do
    token = @subscriber.to_sgid(for: "unsubscribe", expires_in: 30.days).to_s
    travel 90.days do
      assert_nil GlobalID::Locator.locate_signed(token, for: "unsubscribe")
      post "/unsubscribe/#{token}"
      assert_not @subscriber.reload.subscribed
    end
  end

  test "a token that was changed, or signed for something else, is refused" do
    payload, signature = @subscriber.to_sgid(for: "unsubscribe").to_s.split("--")
    other = @team.subscribers.create!(email: "other@example.com", external_id: "u-2", subscribed: true)
    [
      "#{other.to_sgid(for: "unsubscribe").to_s.split("--").first}--#{signature}",
      payload,
      "#{payload}--",
      @subscriber.to_sgid(for: "something_else").to_s,
      @subscriber.to_sgid.to_s,
      @team.to_sgid(for: "unsubscribe").to_s
    ].each do |token|
      get "/unsubscribe/#{token}"
      assert_match(/invalid or expired/i, response.body)
    end
    assert_equal [true, true], [@subscriber, other].map { it.reload.subscribed }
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

  test "GET unsubscribes every row of the team that has the address" do
    imported = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    legacy = create_legacy_subscriber(@team, "U@Example.com", external_id: "u-legacy", subscribed: true)
    [@subscriber, imported, legacy].each { |row| row.subscribe("newsletter") }

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    [@subscriber, imported, legacy].each do |row|
      assert_not row.reload.subscribed
      assert_not_nil row.unsubscribed_at
      assert_equal @subscriber.unsubscribed_at, row.unsubscribed_at
      assert_not row.subscribed?("newsletter")
    end
  end

  test "POST one-click unsubscribes every row of the team that has the address" do
    imported = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    legacy = create_legacy_subscriber(@team, "U@Example.com", external_id: "u-legacy", subscribed: true)

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    [@subscriber, imported, legacy].each do |row|
      assert_not row.reload.subscribed
      assert_not_nil row.unsubscribed_at
    end
  end

  test "GET through a row stored with spaces around the address unsubscribes that row too" do
    legacy = create_legacy_subscriber(@team, " u@example.com ", external_id: "u-legacy", subscribed: true)
    [@subscriber, legacy].each { |row| row.subscribe("newsletter") }

    get "/unsubscribe/#{legacy.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    [@subscriber, legacy].each do |row|
      assert_not row.reload.subscribed
      assert_not row.subscribed?("newsletter")
    end
  end

  test "the next campaign does not mail an address that unsubscribed through another row" do
    @team.subscribers.create!(email: "u@example.com", subscribed: true)
    @team.subscribers.create!(email: "reader@example.com", subscribed: true)

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"
    assert_response :success

    campaign = create(
      :campaign,
      team: @team,
      status: "draft",
      all_subscribers_confirmed: true,
      body_markdown: "Hi",
      plain_text_only: true
    )

    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      SendCampaignJob.perform_now(campaign.id)
    ensure
      Rails.application.config.ses_client = original
    end

    assert_equal ["reader@example.com"], campaign.deliveries.sent.map { |delivery| delivery.subscriber.email }
  end

  test "another team's subscriber with the same address stays subscribed" do
    other_team_subscriber = create(:team).subscribers.create!(email: "u@example.com", subscribed: true)
    other_team_subscriber.subscribe("newsletter")

    get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert other_team_subscriber.reload.subscribed
    assert_nil other_team_subscriber.unsubscribed_at
    assert other_team_subscriber.subscribed?("newsletter")
  end

  test "an already-unsubscribed duplicate row keeps its earlier unsubscribed_at" do
    earlier = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    earlier.update_columns(subscribed: false, unsubscribed_at: 3.days.ago.floor)

    assert_no_changes -> { earlier.reload.unsubscribed_at } do
      get "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"
    end

    assert_response :success
    assert_not earlier.reload.subscribed
  end
end
