# frozen_string_literal: true

require "test_helper"
require "support/ai_packs"

class Account::AIPacksControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include AIPacks

  setup do
    @user = create(:onboarded_user)
    @user.update_columns(email_verified_at: Time.current)
    @team = @user.current_team
    sign_in @user
    Account::AIPacksController.cache_store.clear
  end

  def ai_page
    get account_team_ai_path(@team)
    assert_response :ok
    css_select("#extra-ai").text.squish
  end

  def used_up
    used 2
    AI::Allowance.new(@team).settle
  end

  test "an admin buys a pack, comes back, and sees it" do
    assert_match "$5 for about 200 more requests", ai_page
    assert_match "One-time purchase. Unused packs are refundable within 30 days.", ai_page
    assert_select "#extra-ai form[action='#{account_team_ai_packs_path(@team)}'][data-turbo=false] button", "Buy for $5"

    FakeStripe.run do |stripe|
      post account_team_ai_packs_path(@team)
      assert_redirected_to "https://checkout.example.test/cs_1"
      purchase = @team.ai_purchases.first
      assert_equal account_team_ai_pack_url(@team, purchase.id), stripe.requests.last[:params]["success_url"]

      get account_team_ai_pack_path(@team, purchase.id)
      assert_redirected_to account_team_ai_path(@team)
      assert_match "still being confirmed", flash[:notice]

      stripe.pay("cs_1")
      get account_team_ai_pack_path(@team, purchase.id)
      assert_match "The AI was added", flash[:notice]
    end
    assert_match "About 200 requests bought and not used yet", ai_page
    assert_select "[data-note=ai-bought] li", /, \$5\z/

    AI::Purchase.update_all(refunded_cents: 500)
    ai_page
    assert_select "[data-note=ai-bought] li", /, \$5, refunded\z/
  end

  test "both links in the chats lead to the page" do
    used_up
    notice = access.notice
    assert_equal [account_team_ai_path(@team)] * 2, notice.values_at(:more, :own_key)
    assert_match "Your team has used this month's AI", ai_page
  end

  test "only admins with a confirmed address buy, and only for their own team" do
    @user.update_columns(email_verified_at: nil)
    post account_team_ai_packs_path(@team)
    assert_match "Confirm your email", flash[:alert]

    editor, stranger = Array.new(2) { create(:onboarded_user).tap { |user| user.update_columns(email_verified_at: Time.current) } }
    Membership.create!(user: editor, team: @team, user_email: editor.email)
    editor.update!(current_team: @team)
    sign_in editor
    assert_match "Only a team admin can buy it", ai_page
    assert_select "#extra-ai form", false
    post account_team_ai_packs_path(@team)
    refute_match "checkout", response.location.to_s

    sign_in stranger
    post account_team_ai_packs_path(@team)
    refute_match "checkout", response.location.to_s
    assert_equal 0, AI::Purchase.count
  end

  test "somebody else's payment can't be looked at from another team" do
    purchase = AI::Purchase.create!(team: create(:team), price_cents: 500, currency: "usd", ai_micros: 1, checkout_session_id: "cs_1")
    FakeStripe.run do |stripe|
      get account_team_ai_pack_path(@team, purchase.id)
      assert_redirected_to account_team_ai_path(@team)
      assert_empty stripe.requests
    end
  end

  test "when Stripe is down, nothing is charged and the page says so" do
    FakeStripe.run do |stripe|
      stripe.fail_with(500, type: "api_error", message: "secret detail")
      post account_team_ai_packs_path(@team)
      assert_redirected_to account_team_ai_path(@team)
      assert_match "Nothing was charged", flash[:alert]
    end
  end

  test "ten tries an hour" do
    FakeStripe.run do
      10.times { post account_team_ai_packs_path(@team) }
      assert_match "checkout.example.test", response.location
      post account_team_ai_packs_path(@team)
      assert_match "10 tries", flash[:alert]
    end
  end

  # What a copy of the app shows that sells nothing.
  test "without packs or without Stripe there is no trace of buying" do
    paddle = -> { ENV["PADDLE_SECRET_KEY"] = "made-up" }
    [-> { sell(**AIPacks::PACK.keys.index_with { nil }) }, -> { sell && ENV.delete("STRIPE_SECRET_KEY") }, paddle].each do |setting|
      setting.call
      used_up
      assert_nil access.notice[:more]
      assert_empty ai_page
      assert_no_match(/\bbuy\b|pack|extra AI/i, css_select("main, body").first.text)
      get "/terms"
      assert_no_match(/extra AI|pack/i, response.body)
      get "/privacy"
      assert_no_match(/extra AI/i, response.body)
    end

    ENV.delete("PADDLE_SECRET_KEY")
    ENV["STRIPE_SECRET_KEY"] = "sk_test_unused"
    sell AI_MONTHLY_LIMIT_PER_TEAM: nil
    get account_team_ai_path(@team)
    assert_response :not_found
    get "/terms"
    assert_no_match(/extra AI|pack/i, response.body)
    get "/privacy"
    assert_no_match(/extra AI/i, response.body)
  ensure
    ENV.delete("PADDLE_SECRET_KEY")
  end

  test "with a key of its own a team sees nothing to buy" do
    AI::Key.create!(team: @team, api_key: "sk-ant-api03-example-key", saved_at: Time.current)
    assert_empty ai_page
  end

  test "the terms on packs, with the days that are set, only while they are for sale" do
    fees = lambda do
      get "/terms"
      css_select("main, body").first.text.squish[/5\. Fees.*?6\. /]
    end
    without = "The price is shown before you subscribe, and you are never charged without subscribing."
    assert_includes fees.call, "All prices are shown before purchase. Additional AI usage may be purchased separately. " \
      "Purchases are one-time, non-recurring charges and do not expire. Unused purchases are refundable within 30 days of payment. " \
      "Partially used purchases are non-refundable. When a subscription ends"
    assert_not_includes fees.call, without
    get "/privacy"
    assert_match "the paid plan and extra AI", response.body

    sell AI_PACK_REFUND_DAYS: "14"
    assert_match "refundable within 14 days of payment", fees.call
    sell AI_PACK_REFUND_DAYS: "0"
    assert_match "do not expire. Purchases are non-refundable. When", fees.call
    assert_match "One-time purchase. Packs are not refundable.", ai_page

    sell(**AIPacks::PACK.keys.index_with { nil })
    assert_includes fees.call, without
    assert_no_match(/All prices|Additional AI/, fees.call)
  end

  test "deleting a team warns about extra AI that is left" do
    get edit_account_team_path(@team)
    assert_no_match(/extra AI it bought/, response.body)
    AI::Allowance.new(@team).add(4, reference: "stripe:pi_1")
    get edit_account_team_path(@team)
    assert_match(/extra AI it bought/, response.body)
  end
end
