require "test_helper"
require "support/billing_test_helper"

class Account::Billing::Stripe::SubscriptionsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include BillingTestHelper

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @subscription = create_stripe_subscription(@team)
    @other_subscription = create_stripe_subscription(create(:team))
    sign_in @user
  end

  test "returning from a paid checkout activates the subscription" do
    period_end = 1.month.from_now.to_i
    session = checkout_session_for(@subscription)
    stub_stripe(session, stripe_subscription(session.subscription, period_end: period_end))

    finish_checkout(session.id)

    assert_redirected_to account_team_path(@team)
    assert_equal I18n.t("billing/stripe/subscriptions.notifications.refreshed"), flash[:notice]
    assert_equal session.subscription, @subscription.reload.stripe_subscription_id
    assert_equal "active", @subscription.generic_subscription.status
    assert_equal period_end, @subscription.generic_subscription.cycle_ends_at.to_i
    assert_equal session.customer, @team.reload.stripe_customer_id
    assert_equal @subscription.generic_subscription, @team.current_billing_subscription
  end

  test "loading the return page again changes nothing" do
    session = checkout_session_for(@subscription)
    stub_stripe(session, stripe_subscription(session.subscription))
    finish_checkout(session.id)
    follow_redirect!
    before = billing_state

    finish_checkout(session.id)

    assert_redirected_to account_team_path(@team)
    assert_equal I18n.t("billing/stripe/subscriptions.notifications.up_to_date"), flash[:notice]
    assert_equal before, billing_state
  end

  test "the return page reports the subscription as Stripe has it now" do
    session = checkout_session_for(@subscription)
    {
      {status: "canceled"} => "canceled",
      {status: "canceled", cancel_at_period_end: true} => "canceled",
      {status: "past_due"} => "overdue",
      {status: "active", cancel_at_period_end: true} => "canceling",
      {status: "active", cancel_at: 1.month.from_now.to_i} => "canceling",
      {status: "active"} => "active"
    }.each do |attributes, expected|
      stub_stripe(session, stripe_subscription(session.subscription, **attributes))
      finish_checkout(session.id)
      assert_equal expected, @subscription.generic_subscription.reload.status, attributes.inspect
    end
  end

  test "a subscription keeps following its first checkout" do
    @subscription.update!(stripe_subscription_id: "sub_first")
    session = checkout_session_for(@subscription, subscription: "sub_second")
    stub_stripe(session, stripe_subscription("sub_second"))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a checkout at a retired price still activates the subscription" do
    session = checkout_session_for(@subscription)
    stub_stripe(session, stripe_subscription(session.subscription, price: "price_retired"))

    finish_checkout(session.id)

    assert_equal "active", @subscription.generic_subscription.reload.status
  end

  test "a checkout for a price outside the catalog isn't matched" do
    session = checkout_session_for(@subscription)
    ["price_other", nil].each do |price|
      stub_stripe(session, stripe_subscription(session.subscription, price: price))
      assert_not_matched { finish_checkout(session.id) }
    end
  end

  test "a price without a configured Stripe id doesn't count as the catalog" do
    ENV["STRIPE_PRODUCT_PRO_MONTHLY_2026_PRICE_ID"] = nil
    session = checkout_session_for(@subscription)
    stub_stripe(session, stripe_subscription(session.subscription, price: nil))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a payment link isn't matched" do
    session = checkout_session_for(@subscription, payment_link: "plink_1")
    stub_stripe(session, stripe_subscription(session.subscription))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a subscription goes through checkout once" do
    @subscription.update!(stripe_subscription_id: "sub_first")
    generic = @subscription.generic_subscription
    generic.update!(status: "active")
    generic.included_prices.create!(price_id: "pro_monthly_2026", quantity: 1)

    post checkout_account_billing_stripe_subscription_path(@subscription)

    assert_redirected_to account_team_billing_subscriptions_path(@team)
    assert_equal ["pro_monthly_2026"], generic.included_prices.pluck(:price_id)
  end

  test "returning with a different team's checkout changes nothing" do
    session = checkout_session_for(@other_subscription)
    stub_stripe(session, stripe_subscription(session.subscription))

    assert_not_matched { finish_checkout(session.id) }
    assert_nil @team.current_billing_subscription
  end

  test "each subscription is matched to its own checkout" do
    session = checkout_session_for(create_stripe_subscription(@team))
    stub_stripe(session, stripe_subscription(session.subscription))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a checkout without a reference isn't matched" do
    session = checkout_session_for(@subscription, client_reference_id: nil)
    stub_stripe(session, stripe_subscription(session.subscription))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a checkout is matched to the team's existing customer" do
    @team.update!(stripe_customer_id: "cus_team")
    session = checkout_session_for(@subscription, customer: "cus_other")
    stub_stripe(session, stripe_subscription(session.subscription))

    assert_not_matched { finish_checkout(session.id) }
  end

  test "a one-time payment isn't matched" do
    session = checkout_session_for(@subscription, mode: "payment", subscription: nil)
    stub_stripe(session)

    assert_not_matched { finish_checkout(session.id) }
  end

  test "an unknown or missing session isn't matched" do
    stub_stripe

    assert_not_matched { finish_checkout("cs_unknown") }
    assert_not_matched { finish_checkout(nil) }
    assert_not_matched { finish_checkout("..") }
    assert_not_matched { finish_checkout({id: "cs_unknown"}) }
  end

  test "an unpaid checkout waits for the webhook" do
    session = checkout_session_for(@subscription, payment_status: "unpaid")
    stub_stripe(session)

    assert_no_changes -> { billing_state } do
      finish_checkout(session.id)
    end
    assert_redirected_to account_team_path(@team)
    assert_equal I18n.t("billing/stripe/subscriptions.notifications.checkout_waiting"), flash[:notice]
  end

  test "billing pages are scoped to the team" do
    session = checkout_session_for(@other_subscription)
    stub_stripe(session, stripe_subscription(session.subscription))
    portal_customers = stub_billing_portal
    @other_subscription.team.update!(stripe_customer_id: "cus_other")

    get refresh_account_billing_stripe_subscription_path(@other_subscription, session_id: session.id)
    post portal_account_billing_stripe_subscription_path(@other_subscription)

    assert_equal "initiated", @other_subscription.generic_subscription.reload.status
    assert_empty portal_customers
  end

  test "the portal opens for the team's customer" do
    @team.update!(stripe_customer_id: "cus_team")
    customers = stub_billing_portal

    post portal_account_billing_stripe_subscription_path(@subscription)

    assert_redirected_to "https://portal.example.test/session"
    assert_equal ["cus_team"], customers
  end

  test "the portal waits until the team has a customer" do
    other_session = checkout_session_for(@other_subscription)
    stub_stripe(other_session, stripe_subscription(other_session.subscription))
    customers = stub_billing_portal

    finish_checkout(other_session.id)
    post portal_account_billing_stripe_subscription_path(@subscription)

    assert_redirected_to account_team_billing_subscriptions_path(@team)
    assert_empty customers
  end

  private

  def finish_checkout(session_id)
    get refresh_account_billing_stripe_subscription_path(@subscription), params: {session_id: session_id}.compact
  end

  def billing_state
    [@subscription.reload.stripe_subscription_id, *@subscription.generic_subscription.reload.values_at(:status, :cycle_ends_at), @team.reload.stripe_customer_id]
  end

  def assert_not_matched(&block)
    assert_no_changes(-> { billing_state }, &block)
    assert_redirected_to account_team_billing_subscriptions_path(@team)
    assert_equal I18n.t("billing/stripe/subscriptions.notifications.checkout_not_matched"), flash[:alert]
  end
end
