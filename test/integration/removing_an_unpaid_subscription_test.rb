require "test_helper"
require "support/billing_test_helper"

# Removing a subscription that is still waiting for its checkout.
class RemovingAnUnpaidSubscriptionTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include BillingTestHelper

  PAID = I18n.t("activerecord.errors.models.billing/subscription.attributes.base.already_paid")
  NOT_CLOSED = I18n.t("activerecord.errors.models.billing/subscription.attributes.base.checkout_not_closed")

  setup do
    # These tests use FakeStripe instead of the helper's stubs.
    @restore_stripe.reverse_each(&:call).clear
    @user = create(:onboarded_user)
    @team = @user.current_team
    @row = create_stripe_subscription(@team)
    @row.remember_checkout_session("cs_1")
    @subscription = @row.generic_subscription
    sign_in @user
  end

  teardown { Stripe::Instrumentation.unsubscribe(:request_begin, :while_closing) }

  test "closes its checkout, then removes it" do
    with_session do |stripe|
      delete account_billing_subscription_path(@subscription)
      assert_redirected_to account_team_billing_subscriptions_path(@team)
      assert_equal I18n.t("billing/subscriptions.notifications.destroyed"), flash[:notice]
      assert_equal "expired", stripe.sessions["cs_1"][:status]
      assert_removed
    end
  end

  test "closes every checkout opened for it" do
    @row.remember_checkout_session("cs_2")
    with_session do |stripe|
      stripe.add_session("cs_2", client_reference_id: @row.id)
      assert @subscription.destroy
      assert_equal %w[expired expired], stripe.sessions.values.pluck(:status)
    end
  end

  test "a checkout that has closed by itself doesn't get in the way" do
    with_session(status: "expired") do |stripe|
      assert @subscription.destroy
      assert_equal ["GET /v1/checkout/sessions/cs_1"], stripe.paths
      assert_removed
    end
  end

  test "is refused when it was already paid" do
    with_session(status: "complete", subscription: "sub_1") do |stripe|
      stripe.add_subscription("sub_1")
      delete account_billing_subscription_path(@subscription)
      assert_redirected_to account_team_billing_subscriptions_path(@team)
      assert_equal PAID, flash[:alert]
      assert_nil flash[:notice]
      assert_kept
      assert_empty stripe.cancelled
    end
  end

  test "is refused when it's linked to a subscription that's running" do
    @row.update!(stripe_subscription_id: "sub_1")
    with_session(status: "expired") do |stripe|
      stripe.add_subscription("sub_1", status: "incomplete")
      assert_refused PAID
    end
  end

  test "is refused when it's paid just before we close the checkout" do
    with_session do |stripe|
      stripe.fail_with(400, type: "invalid_request_error", message: "Only open sessions can be expired.", only: /expire/)
      assert_refused PAID
    end
  end

  test "a paid subscription that has ended can be removed" do
    with_session(status: "complete", subscription: "sub_1") do |stripe|
      stripe.add_subscription("sub_1", status: "canceled")
      assert @subscription.destroy
      assert_removed
    end
  end

  test "removes nothing when Stripe fails" do
    with_session do |stripe|
      stripe.fail_with(500, type: "api_error", message: "Stripe is down", only: /expire/)
      delete account_billing_subscription_path(@subscription), as: :json
      assert_response :unprocessable_entity
      assert_equal({"base" => [NOT_CLOSED]}, response.parsed_body)
      assert_kept
      assert_raises(ActiveRecord::RecordNotDestroyed) { @subscription.destroy! }
    end
  end

  test "removes nothing when another checkout is opened while the first is closing" do
    with_session do
      while_closing { Billing::Stripe::Subscription.find(@row.id).remember_checkout_session("cs_2") }
      assert_refused NOT_CLOSED
    end
  end

  test "leaves the team's other subscriptions alone" do
    other = create_stripe_subscription(@team, status: "active", stripe_subscription_id: "sub_2")
    @team.update!(stripe_customer_id: "cus_1")
    with_session do |stripe|
      stripe.add_subscription("sub_2")
      assert @subscription.destroy
      assert_empty stripe.cancelled
      assert Billing::Stripe::Subscription.exists?(other.id)
    end
  end

  test "deleting the team doesn't ask about each subscription again" do
    with_session do |stripe|
      assert @team.destroy
      assert_equal 1, stripe.paths.grep(/expire/).size
    end
  end

  test "a subscription that doesn't use Stripe is removed without calling it" do
    external = Billing::Subscription.create!(team: @team, provider_subscription: Billing::External::Subscription.create!(team: @team))
    with_session do |stripe|
      assert external.destroy
      assert_empty stripe.requests
    end
  end

  private

  def with_session(**attributes)
    FakeStripe.run do |stripe|
      stripe.add_session("cs_1", client_reference_id: @row.id, **attributes)
      yield stripe
    end
  end

  def while_closing(&block)
    Stripe::Instrumentation.subscribe(:request_begin, :while_closing) do |event|
      if event.method == :post
        Stripe::Instrumentation.unsubscribe(:request_begin, :while_closing)
        block.call
      end
    end
  end

  def assert_refused(message)
    assert_not @subscription.destroy
    assert_equal [message], @subscription.errors.full_messages
    assert_kept
  end

  def assert_kept
    assert Billing::Subscription.exists?(@subscription.id)
    assert Billing::Stripe::Subscription.exists?(@row.id)
  end

  def assert_removed
    assert_not Billing::Subscription.exists?(@subscription.id)
    assert_not Billing::Stripe::Subscription.exists?(@row.id)
  end
end
