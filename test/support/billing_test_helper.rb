# Turns billing on for a test and stands in for the Stripe API, so nothing
# here reaches the network. Stripe objects are real ones, built from hashes.
module BillingTestHelper
  extend ActiveSupport::Concern

  STRIPE_ENV = {
    "STRIPE_SECRET_KEY" => "sk_test_unused",
    "STRIPE_PRODUCT_PRO_MONTHLY_2027_PRICE_ID" => "price_on_sale",
    "STRIPE_PRODUCT_PRO_MONTHLY_2026_PRICE_ID" => "price_retired"
  }

  included do
    setup do
      @original_stripe_env = STRIPE_ENV.keys.index_with { |key| ENV[key] }
      ENV.update(STRIPE_ENV)
      # Ability leaves this out when no Stripe key was set at boot.
      Ability.include(Billing::AbilitySupport)
      @restore_stripe = []
      stub_stripe
    end

    teardown do
      @restore_stripe.reverse_each(&:call)
      ENV.update(@original_stripe_env)
    end
  end

  def create_stripe_subscription(team, status: "initiated", stripe_subscription_id: nil)
    subscription = create(:billing_stripe_subscription, team: team, stripe_subscription_id: stripe_subscription_id)
    create(:billing_subscription, team: team, provider_subscription: subscription, status: status, cycle_ends_at: nil)
    subscription
  end

  def checkout_session_for(subscription, **attributes)
    Stripe::Checkout::Session.construct_from({
      id: "cs_#{subscription.id}",
      object: "checkout.session",
      mode: "subscription",
      status: "complete",
      payment_status: "paid",
      client_reference_id: subscription.id.to_s,
      customer: "cus_#{subscription.id}",
      subscription: "sub_#{subscription.id}"
    }.merge(attributes))
  end

  def stripe_subscription(id, status: "active", cancel_at_period_end: false, cancel_at: nil, period_end: 1.month.from_now.to_i, price: "price_on_sale")
    Stripe::Subscription.construct_from(
      id: id,
      object: "subscription",
      status: status,
      cancel_at_period_end: cancel_at_period_end,
      cancel_at: cancel_at,
      items: {object: "list", data: [{id: "si_1", object: "subscription_item", current_period_end: period_end, price: {id: price, object: "price"}}]}
    )
  end

  # Answers Stripe::Checkout::Session.retrieve and Stripe::Subscription.retrieve
  # from the given objects, and the way Stripe does for an unknown id.
  def stub_stripe(*objects)
    records = objects.index_by(&:id)
    [Stripe::Checkout::Session, Stripe::Subscription].each do |resource|
      replace_singleton_method(resource, :retrieve) do |id|
        records[id] || raise(Stripe::InvalidRequestError.new("No such object: '#{id}'", "id"))
      end
    end
  end

  # Records the customer of each portal session that gets opened.
  def stub_billing_portal
    customers = []
    replace_singleton_method(Stripe::BillingPortal::Session, :create) do |attributes|
      customers << attributes[:customer]
      Stripe::BillingPortal::Session.construct_from(id: "bps_1", url: "https://portal.example.test/session")
    end
    customers
  end

  private

  def replace_singleton_method(receiver, name, &implementation)
    original = receiver.method(name)
    owned = receiver.singleton_methods(false).include?(name)
    receiver.define_singleton_method(name, &implementation)
    @restore_stripe << lambda do
      receiver.singleton_class.remove_method(name)
      receiver.define_singleton_method(name, original) if owned
    end
  end
end
