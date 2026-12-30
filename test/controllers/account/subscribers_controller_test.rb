require "test_helper"

# Regression tests for B1/B9 (deep QA 2026-05-13):
# Once a subscriber existed, every page that rendered the subscriber row crashed
# with `I18n::MissingInterpolationArgument :subscriber_name` — the destroy
# confirmation locale string referenced `%{subscriber_name}` but `model_locales`
# could not always supply it (e.g. when `label_string.presence` was nil).
#
# These tests guarantee the dashboard, subscribers index, show, edit, and new
# pages all return 200 with at least one subscriber present.
class Account::SubscribersControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    # Create a subscriber so the destroy-confirm interpolation actually runs.
    @subscriber = @team.subscribers.create!(email: "qa-regression@example.com")
  end

  test "team dashboard renders without I18n interpolation crash when subscribers exist" do
    get account_team_url(@team)
    assert_response :success
  end

  test "subscribers index renders without I18n interpolation crash" do
    get account_team_subscribers_url(@team)
    assert_response :success
  end

  test "subscribers show renders without I18n interpolation crash" do
    get account_subscriber_url(@subscriber)
    assert_response :success
  end

  test "updating subscriber attributes through the account normalizes the submitted map" do
    patch account_subscriber_url(@subscriber), params: {subscriber: {custom_attributes: {feature_tags: "billing,crm"}}}
    assert_redirected_to account_subscriber_url(@subscriber)
    assert_equal({"feature_tags" => %w[billing crm]}, @subscriber.reload.custom_attributes)
  end

  test "unticking Subscribed holds against a later sync, and ticking it brings them back" do
    patch account_subscriber_url(@subscriber), params: {subscriber: {subscribed: "0"}}
    assert @subscriber.reload.unsubscribed_at
    assert Subscribers::Sync.save!(@subscriber, subscribed: true)
    refute @subscriber.reload[:subscribed]

    patch account_subscriber_url(@subscriber), params: {subscriber: {name: "Jane", subscribed: "0"}}
    refute @subscriber.reload[:subscribed]

    patch account_subscriber_url(@subscriber), params: {subscriber: {subscribed: "1"}}
    assert @subscriber.reload[:subscribed]
    assert_nil @subscriber.unsubscribed_at
  end

  test "the external ID field can be left blank for more than one subscriber" do
    %w[first second].each do |name|
      post account_team_subscribers_url(@team), params: {subscriber: {email: "#{name}@example.com", external_id: ""}}
      assert_response :redirect
    end
    created = @team.subscribers.where.not(id: @subscriber.id)
    assert_equal [nil, nil], created.pluck(:external_id)

    created.each do |subscriber|
      patch account_subscriber_url(subscriber), params: {subscriber: {name: "Renamed", external_id: ""}}
      assert_redirected_to account_subscriber_url(subscriber)
    end
  end

  test "the timeline links a clicked web page but not a clicked javascript: URL" do
    campaign = @team.campaigns.create!(subject: "Hello", body_mjml: "<mjml></mjml>", status: "sent")
    delivery = campaign.deliveries.create!(subscriber: @subscriber, sent_at: 1.hour.ago, clicked_at: 1.minute.ago, status: "sent")
    click = delivery.click_events.create!(clicked_at: 1.minute.ago, url: "https://example.com/a")

    get account_subscriber_url(@subscriber)
    assert_select "a[href=?]", "https://example.com/a", count: 2

    click.update!(url: "javascript:alert(1)")
    get account_subscriber_url(@subscriber)
    assert_select "a[href^=?]", "javascript:", count: 0
    assert_select "a[href=?]", account_campaign_path(campaign), text: "Clicked: Hello"
    assert_includes response.body, "javascript:alert(1)"
  end

  test "subscribers show lists the subscriber's tags" do
    @subscriber.add_tag!("Connected Accts")
    get account_subscriber_url(@subscriber)
    assert_select "[data-subscriber-tags] span", text: "Connected Accts"
  end

  test "subscribers edit renders without I18n interpolation crash" do
    get edit_account_subscriber_url(@subscriber)
    assert_response :success
  end

  test "subscribers new renders" do
    get new_account_team_subscriber_url(@team)
    assert_response :success
  end

  # Belt-and-suspenders: the destroy confirmation string must only reference
  # interpolation variables that model_locales reliably supplies (team_name).
  test "destroy confirmation locale only references team_name interpolation" do
    string = I18n.t("subscribers.buttons.confirmations.destroy",
      team_name: @team.name, teams_possessive: "#{@team.name}'s")
    assert_match @team.name, string
    refute_match(/%\{/, string, "locale string still has unresolved interpolation")
  end

  test "search matches _ and % in the query literally" do
    @team.subscribers.create!(email: "annual@example.com", external_id: "pro_annual")
    @team.subscribers.create!(email: "lookalike@example.com", external_id: "proXannual")
    @team.subscribers.create!(email: "percent@example.com", name: "50% off")

    get search_account_team_subscribers_url(@team, q: "pro_", format: :json)
    assert_equal ["annual@example.com"], JSON.parse(response.body).map { |s| s["email"] }

    get search_account_team_subscribers_url(@team, q: "50%", format: :json)
    assert_equal ["percent@example.com"], JSON.parse(response.body).map { |s| s["email"] }
  end

  test "search finds a subscriber by email whatever the capitals, including legacy rows" do
    lower = @team.subscribers.create!(email: "lower@example.com")
    legacy = create_legacy_subscriber(@team, "Legacy@Example.com")
    create_legacy_subscriber(create(:team), "Legacy@Example.com")

    get search_account_team_subscribers_url(@team, q: "LOWER@example.com", format: :json)
    assert_equal [lower.id], JSON.parse(response.body).map { |s| s["id"] }

    get search_account_team_subscribers_url(@team, q: "legacy@example.com", format: :json)
    assert_equal [legacy.id], JSON.parse(response.body).map { |s| s["id"] }
  end
end
