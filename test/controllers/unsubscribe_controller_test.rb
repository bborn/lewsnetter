require "test_helper"

class UnsubscribeControllerTest < ActionDispatch::IntegrationTest
  setup do
    @team = create(:team)
    @subscriber = @team.subscribers.create!(
      email: "u@example.com", external_id: "u-1", subscribed: true
    )
  end

  def link(row = @subscriber) = "/unsubscribe/#{row.to_signed_global_id(for: "unsubscribe")}"

  # Everything an unsubscribe changes, in the whole database.
  def subscriptions
    [Subscriber.order(:id).map(&:attributes), Mailkick::Subscription.order(:id).map(&:attributes)]
  end

  def assert_asks(email = @subscriber.email)
    assert_response :success
    assert_select "h1", "Stop emails from #{@team.name}?"
    assert_select "p", "#{email} will be removed from #{@team.name}'s mailing list."
    assert_select "form button", "Unsubscribe"
  end

  test "opening the link, or a scanner's GET or HEAD, changes nothing" do
    twin = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    [@subscriber, twin].each { |row| row.subscribe("newsletter") }

    assert_no_changes -> { subscriptions } do
      writes = capture_writes do
        get link
        assert_asks
        head link
        assert_response :success
      end
      assert_empty writes
    end
  end

  test "the page's button is a plain form back to the same address, and unsubscribes" do
    path = link
    with_forgery_protection { get path }
    form = css_select("form").sole
    # No token is sent, because a mail app's POST has none and isn't checked.
    # Turbo would ignore the answer, which isn't a redirect.
    assert_equal [path, "post", "false"], [form["action"], form["method"], form["data-turbo"]]
    assert_empty form.css("input[name=authenticity_token]")

    post form["action"]
    assert_select "h1", "You've been unsubscribed."
    assert_select "p", /We've removed\s+u@example\.com\s+from #{Regexp.escape(@team.name)}'s mailing list\.\s+You won't receive any more campaigns\./
    assert_not @subscriber.reload.subscribed
    assert_not_nil @subscriber.unsubscribed_at
  end

  # What Gmail and Apple Mail do (RFC 8058): one POST and nothing before it.
  test "one-click POST unsubscribes without a visit, a cookie or a token" do
    with_forgery_protection do
      # It is really on: another form is refused without its token.
      post "/users/sign_in", params: {user: {email: "x@example.com"}}
      assert_response :unprocessable_entity
      reset!

      assert_empty cookies.to_hash
      post link, params: "List-Unsubscribe=One-Click", headers: {"CONTENT_TYPE" => "application/x-www-form-urlencoded"}
      assert_response :success
      assert_not @subscriber.reload.subscribed
    end
  end

  test "opening the link after unsubscribing shows the done page and changes nothing" do
    @subscriber.update_columns(subscribed: false, unsubscribed_at: 3.days.ago)
    assert_no_changes -> { subscriptions } do
      get link
    end
    assert_select "h1", "You've been unsubscribed."
    assert_select "form", 0
  end

  test "as long as one row with the address would still get mail, there is a button" do
    twin = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    [[@subscriber, twin], [twin, @subscriber]].each do |off, on|
      off.update_columns(subscribed: false, unsubscribed_at: 3.days.ago)
      on.update_columns(subscribed: true, unsubscribed_at: nil)
      [off, on].each do |row|
        get link(row)
        assert_asks
      end
    end

    # Someone with the address on another team doesn't count.
    create(:team).subscribers.create!(email: "u@example.com", subscribed: true)
    post link
    get link(twin)
    assert_select "h1", "You've been unsubscribed."
  end

  test "the link in an email still unsubscribes a year later" do
    path = URI(UnsubscribeUrlHelper.url_for(subscriber: @subscriber)).path

    travel 1.year do
      get path
      assert_asks
      post path
      assert_response :success
      assert_not @subscriber.reload.subscribed
    end
  end

  test "a link sent with the old 30-day expiry works after it has run out" do
    token = @subscriber.to_sgid(for: "unsubscribe", expires_in: 30.days).to_s
    travel 90.days do
      assert_nil GlobalID::Locator.locate_signed(token, for: "unsubscribe")
      get "/unsubscribe/#{token}"
      assert_asks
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
      %i[get post].each do |method|
        public_send(method, "/unsubscribe/#{token}")
        assert_match(/invalid or expired/i, response.body)
      end
    end
    assert_equal [true, true], [@subscriber, other].map { it.reload.subscribed }
  end

  test "invalid token renders the invalid-link page (200) and does not mutate any subscriber" do
    # "preview-only" is the link in a test email.
    %w[not-a-real-token preview-only].product(%i[get post]).each do |token, method|
      public_send(method, "/unsubscribe/#{token}")
      assert_response :success
      assert_match(/invalid or expired/i, response.body)
    end
    head "/unsubscribe/not-a-real-token"
    assert_response :success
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

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert_select "a[href^='mailto:hello@acme.test?']", text: /Re-subscribe/
  end

  test "re-subscribe link falls back to a verified team sender when nothing was delivered" do
    create(:sender_address, team: @team, email: "pending@acme.test", verified: false)
    create(:sender_address, team: @team, email: "news@acme.test", verified: true)

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_select "a[href^='mailto:news@acme.test?']", text: /Re-subscribe/
  end

  test "no re-subscribe link when the team has no sender, and another team's sender is never used" do
    other = create(:team)
    create(:sender_address, team: other, email: "other@elsewhere.test", verified: true)

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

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

  test "the button unsubscribes every row of the team that has the address" do
    imported = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    legacy = create_legacy_subscriber(@team, "U@Example.com", external_id: "u-legacy", subscribed: true)
    [@subscriber, imported, legacy].each { |row| row.subscribe("newsletter") }

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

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

  test "a link to a row stored with spaces around the address unsubscribes both rows" do
    legacy = create_legacy_subscriber(@team, " u@example.com ", external_id: "u-legacy", subscribed: true)
    [@subscriber, legacy].each { |row| row.subscribe("newsletter") }

    post "/unsubscribe/#{legacy.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    [@subscriber, legacy].each do |row|
      assert_not row.reload.subscribed
      assert_not row.subscribed?("newsletter")
    end
  end

  test "the next campaign does not mail an address that unsubscribed through another row" do
    @team.subscribers.create!(email: "u@example.com", subscribed: true)
    @team.subscribers.create!(email: "reader@example.com", subscribed: true)

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"
    assert_response :success

    campaign = create(
      :campaign,
      team: @team,
      sender_address: create(:sender_address, team: @team),
      status: "draft",
      all_subscribers_confirmed: true,
      body_markdown: "Hi#{EMAIL_FOOTER}",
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

    post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"

    assert_response :success
    assert other_team_subscriber.reload.subscribed
    assert_nil other_team_subscriber.unsubscribed_at
    assert other_team_subscriber.subscribed?("newsletter")
  end

  test "an already-unsubscribed duplicate row keeps its earlier unsubscribed_at" do
    earlier = @team.subscribers.create!(email: "u@example.com", subscribed: true)
    earlier.update_columns(subscribed: false, unsubscribed_at: 3.days.ago.floor)

    assert_no_changes -> { earlier.reload.unsubscribed_at } do
      post "/unsubscribe/#{@subscriber.to_signed_global_id(for: "unsubscribe")}"
    end

    assert_response :success
    assert_not earlier.reload.subscribed
  end

  private

  # Off in tests, unlike in the live app.
  def with_forgery_protection
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    yield
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  def capture_writes
    writes = []
    watch = ->(*, payload) { writes << payload[:sql] if payload[:sql].match?(/\A\s*(INSERT|UPDATE|DELETE|REPLACE)/i) }
    ActiveSupport::Notifications.subscribed(watch, "sql.active_record") { yield }
    writes
  end
end
