require "test_helper"
require "support/billing_test_helper"

# A team has one subscription, and one checkout that can be paid.
class OneSubscriptionPerTeamTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include BillingTestHelper

  setup do
    # These tests use FakeStripe instead of the helper's stubs.
    @restore_stripe.reverse_each(&:call).clear
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  teardown { Stripe::Instrumentation.unsubscribe(:request_begin, :before_request) }

  test "choosing a plan in two tabs leaves one checkout that can be paid" do
    FakeStripe.run do |stripe|
      2.times do
        choose_plan
        follow_redirect!
      end
      Billing::Stripe::Subscription.find_each { |row| post checkout_account_billing_stripe_subscription_path(row) }
      assert_equal 1, open_sessions(stripe).size
      assert_equal 1, @team.billing_subscriptions.count
    end
  end

  # A paused subscription has no local status.
  ["initiated", "pending", "trialing", "active", "overdue", "canceling", nil].each do |status|
    test "a plan can't be chosen when there's a subscription that is #{status.inspect}" do
      create_stripe_subscription(@team, status:)
      assert_no_difference(-> { Billing::Subscription.count }) { choose_plan }
      assert_redirected_to account_team_billing_subscriptions_path(@team)
      assert_equal SUBSCRIBED, flash[:alert]
    end
  end

  test "a plan can be chosen again once the old subscription is canceled" do
    create_stripe_subscription(@team, status: "canceled", stripe_subscription_id: "sub_1")
    assert_difference(-> { Billing::Subscription.count }) { choose_plan }
  end

  test "JSON says why a plan can't be chosen" do
    create_stripe_subscription(@team, status: "active")
    choose_plan(as: :json)
    assert_response :unprocessable_entity
    assert_equal({"base" => [SUBSCRIBED]}, response.parsed_body)
  end

  ["pending", "trialing", "active", "overdue", "canceling", nil].each do |status|
    test "checkout doesn't open when this or another subscription is #{status.inspect}" do
      pending = subscription_with_price
      other = create_stripe_subscription(@team, status:)
      FakeStripe.run do |stripe|
        [pending, other].each do |row|
          post checkout_account_billing_stripe_subscription_path(row)
          assert_redirected_to account_team_billing_subscriptions_path(@team)
          assert_equal SUBSCRIBED, flash[:alert]
        end
        assert_empty stripe.requests
      end
    end
  end

  test "checkout doesn't open when another checkout was paid and we haven't heard yet" do
    paid, pending = 2.times.map { subscription_with_price }
    paid.remember_checkout_session("cs_paid")
    FakeStripe.run do |stripe|
      stripe.add_session("cs_paid", client_reference_id: paid.id, status: "complete", subscription: "sub_1")
      stripe.add_subscription("sub_1")
      post checkout_account_billing_stripe_subscription_path(pending)
      assert_equal SUBSCRIBED, flash[:alert]
      assert_empty open_sessions(stripe)
    end
  end

  test "a second checkout closes the first, for the same record or another one" do
    first, second = 2.times.map { subscription_with_price }
    FakeStripe.run do |stripe|
      [first, first, second, first].each do |row|
        post checkout_account_billing_stripe_subscription_path(row)
        id = stripe.sessions.keys.last
        assert_redirected_to "https://checkout.example.test/#{id}"
        assert_equal [id], open_sessions(stripe)
      end
      assert_equal 4, stripe.sessions.size
    end
  end

  test "checkout doesn't open when Stripe can't close the one before" do
    row = subscription_with_price
    FakeStripe.run do |stripe|
      post checkout_account_billing_stripe_subscription_path(row)
      stripe.fail_with(500, type: "api_error", message: "down", only: /expire/)
      post checkout_account_billing_stripe_subscription_path(row)
      assert_redirected_to account_team_billing_subscriptions_path(@team)
      assert_equal NOT_OPENED, flash[:alert]
      assert_equal ["cs_1"], stripe.sessions.keys
    end
  end

  test "of two checkouts opened at the same moment, only the first to be saved can be paid" do
    row, other = 2.times.map { subscription_with_price }
    FakeStripe.run do |stripe|
      while_opening do
        stripe.add_session("cs_other", client_reference_id: other.id)
        other.remember_checkout_session("cs_other")
      end
      post checkout_account_billing_stripe_subscription_path(row)
      assert_equal NOT_OPENED, flash[:alert]
      assert_equal ["cs_other"], open_sessions(stripe)
    end
  end

  test "a double click gets the same checkout twice" do
    row = subscription_with_price
    FakeStripe.run do |stripe|
      # What the other click saves while ours is on its way to Stripe.
      while_opening { Billing::Stripe::Subscription.find(row.id).remember_checkout_session("cs_1") }
      post checkout_account_billing_stripe_subscription_path(row)
      assert_redirected_to "https://checkout.example.test/cs_1"
      assert_equal ["cs_1"], open_sessions(stripe)
    end
  end

  test "a checkout is closed when the person's account goes while it opens" do
    row = subscription_with_price
    FakeStripe.run do |stripe|
      while_opening { Membership.where(user_id: @user.id).update_all(user_id: nil) }
      post checkout_account_billing_stripe_subscription_path(row)
      assert_empty open_sessions(stripe)
    end
  end

  test "the next try after losing that race opens a checkout that can be paid" do
    row, other = 2.times.map { subscription_with_price }
    FakeStripe.run do |stripe|
      while_opening do
        stripe.add_session("cs_other", client_reference_id: other.id)
        other.remember_checkout_session("cs_other")
      end
      post checkout_account_billing_stripe_subscription_path(row)
      post checkout_account_billing_stripe_subscription_path(row)
      assert_redirected_to "https://checkout.example.test/#{stripe.sessions.keys.last}"
      assert_equal [stripe.sessions.keys.last], open_sessions(stripe)
    end
  end

  test "checkouts that can't be paid any more are forgotten" do
    row = subscription_with_price
    %w[cs_expired cs_unknown].each { |id| row.remember_checkout_session(id) }
    FakeStripe.run do |stripe|
      stripe.add_session("cs_expired", client_reference_id: row.id, status: "expired")
      2.times { post checkout_account_billing_stripe_subscription_path(row) }
      assert_equal open_sessions(stripe), row.reload.checkout_session_ids
      assert_equal 1, stripe.paths.count("GET /v1/checkout/sessions/cs_expired")
      assert_equal 1, stripe.paths.count("GET /v1/checkout/sessions/cs_unknown")
    end
  end

  test "a checkout that expired by itself isn't opened again" do
    row = subscription_with_price
    FakeStripe.run do |stripe|
      post checkout_account_billing_stripe_subscription_path(row)
      stripe.sessions["cs_1"][:status] = "expired"
      post checkout_account_billing_stripe_subscription_path(row)
      assert_redirected_to "https://checkout.example.test/cs_2"
    end
  end

  test "both clicks of a double click get the same Stripe key after closing an old checkout" do
    row = subscription_with_price
    row.remember_checkout_session("cs_old")
    first, second = 2.times.map { Billing::Stripe::Subscription.find(row.id) }
    first.forget_checkout_session("cs_old")
    travel 1.second
    second.forget_checkout_session("cs_old")
    assert_equal [first.updated_at, []], [second.reload.updated_at, second.checkout_session_ids]
  end

  test "a list too long for one try gets shorter each time" do
    row = subscription_with_price
    5.times { |n| row.remember_checkout_session("cs_old_#{n}") }
    FakeStripe.run do |stripe|
      # Each answer takes 0.1 seconds, on a clock of its own.
      replace_singleton_method(Billing::CancelTeamSubscriptions, :now) { stripe.requests.size * 0.1 }
      stub_const(Billing::CancelTeamSubscriptions, :WEB_TIME_LIMIT, 0.25.seconds) do
        post checkout_account_billing_stripe_subscription_path(row)
        assert_equal NOT_OPENED, flash[:alert]
        assert_includes 1..4, row.reload.checkout_session_ids.size
        post checkout_account_billing_stripe_subscription_path(row)
        assert_equal ["cs_1"], open_sessions(stripe)
      end
    end
  end

  %w[sk rk].each do |key|
    test "a test checkout is skipped and kept when our key is #{key}_live" do
      row = subscription_with_price
      row.remember_checkout_session("cs_test_1")
      FakeStripe.run do |stripe|
        Stripe.api_key = "#{key}_live_fake"
        other_mode(stripe, "test")
        post checkout_account_billing_stripe_subscription_path(row)
        assert_redirected_to "https://checkout.example.test/cs_1"
        assert_equal ["cs_test_1", "cs_1"], row.reload.checkout_session_ids
        assert @team.destroy
      end
    end

    test "a live checkout stops everything when our key is #{key}_test" do
      row = subscription_with_price
      row.remember_checkout_session("cs_live_1")
      FakeStripe.run do |stripe|
        Stripe.api_key = "#{key}_test_fake"
        other_mode(stripe, "live")
        post checkout_account_billing_stripe_subscription_path(row)
        assert_equal NOT_OPENED, flash[:alert]
        refute @team.destroy
        assert Team.exists?(@team.id)
      end
    end
  end

  test "a checkout that another request closed just before us doesn't count as paid" do
    row = subscription_with_price
    row.remember_checkout_session("cs_old")
    FakeStripe.run do |stripe|
      stripe.add_session("cs_old", client_reference_id: row.id)
      before_request("/cs_old/expire") { stripe.sessions["cs_old"][:status] = "expired" }
      post checkout_account_billing_stripe_subscription_path(row)
      assert_redirected_to "https://checkout.example.test/cs_2"
      assert_equal ["cs_2"], row.reload.checkout_session_ids
    end
  end

  test "a checkout paid just before we close it does" do
    row = subscription_with_price
    row.remember_checkout_session("cs_old")
    FakeStripe.run do |stripe|
      stripe.add_session("cs_old", client_reference_id: row.id)
      before_request("/cs_old/expire") { stripe.sessions["cs_old"][:status] = "complete" }
      post checkout_account_billing_stripe_subscription_path(row)
      assert_equal SUBSCRIBED, flash[:alert]
      assert_empty open_sessions(stripe)
    end
  end

  test "a checkout in our key's own mode is still closed" do
    %w[test live].each do |mode|
      row = subscription_with_price
      row.remember_checkout_session("cs_#{mode}_1")
      FakeStripe.run do |stripe|
        Stripe.api_key = "rk_#{mode}_fake"
        stripe.add_session("cs_#{mode}_1", client_reference_id: row.id)
        assert row.generic_subscription.destroy
        assert_equal "expired", stripe.sessions["cs_#{mode}_1"][:status]
      end
    end
  end

  private

  SUBSCRIBED = "This team already has a subscription. If you just paid, it will update here in a few minutes."
  NOT_OPENED = "We couldn't open the checkout. Please try again in a few minutes."

  def choose_plan(**)
    post account_team_billing_subscriptions_path(@team), params: {
      billing_subscription: {included_prices_attributes: [{price_id: Billing::HostedPrice.current.id}]}
    }, **
  end

  def subscription_with_price
    create_stripe_subscription(@team).tap do |row|
      row.generic_subscription.included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)
    end
  end

  def open_sessions(stripe) = stripe.sessions.values.select { |session| session[:status] == "open" }.pluck(:id)

  # Stripe has it, but not for our key.
  def other_mode(stripe, mode)
    stripe.fail_with(404, type: "invalid_request_error", code: "resource_missing",
      message: "No such checkout.session; a similar object exists in #{mode} mode", only: /cs_#{mode}_1/)
  end

  # Runs the block once, just before a checkout is created.
  def while_opening(&) = before_request("/checkout/sessions", &)

  def before_request(path_end, &block)
    Stripe::Instrumentation.subscribe(:request_begin, :before_request) do |event|
      if event.method == :post && event.path.end_with?(path_end)
        Stripe::Instrumentation.unsubscribe(:request_begin, :before_request)
        block.call
      end
    end
  end
end
