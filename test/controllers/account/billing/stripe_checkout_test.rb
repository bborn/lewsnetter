require "test_helper"

class Account::Billing::StripeCheckoutTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  PRICE_KEY = "STRIPE_PRODUCT_PRO_MONTHLY_2027_PRICE_ID"
  CONTROLLER = Account::Billing::Stripe::SubscriptionsController

  setup do
    @original_price_id = ENV[PRICE_KEY]
    ENV[PRICE_KEY] = "price_on_sale"
    # Ability only grants billing access when a Stripe key is set at boot.
    CONTROLLER.define_method(:current_ability) { Object.new.extend(CanCan::Ability).tap { |ability| ability.can :manage, :all } }
  end

  teardown do
    ENV[PRICE_KEY] = @original_price_id
    CONTROLLER.remove_method(:current_ability)
  end

  test "finishing a checkout started at the retired price charges the price on sale" do
    user = create(:onboarded_user)
    sign_in user
    subscription = create(:billing_stripe_subscription, team: user.current_team, stripe_subscription_id: nil)
    generic = create(:billing_subscription, team: user.current_team, provider_subscription: subscription, status: "initiated")
    generic.included_prices.create!(price_id: "pro_monthly_2026", quantity: 1)

    items = capture_checkout_items { post checkout_account_billing_stripe_subscription_path(subscription) }

    assert_redirected_to "https://checkout.example.test/session"
    assert_equal [{plan: "price_on_sale", quantity: 1}], items
  end

  private

  def capture_checkout_items
    items = nil
    sessions = Stripe::Checkout::Session.singleton_class
    sessions.alias_method :_orig_create, :create
    sessions.define_method(:create) do |attributes, _options = {}|
      items = attributes.dig(:subscription_data, :items)
      Struct.new(:id, :url).new("cs_1", "https://checkout.example.test/session")
    end
    yield
    items
  ensure
    sessions.alias_method :create, :_orig_create
    sessions.remove_method :_orig_create
  end
end
