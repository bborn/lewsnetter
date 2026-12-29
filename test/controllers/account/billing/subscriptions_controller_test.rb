require "test_helper"
require "support/billing_test_helper"

class Account::Billing::SubscriptionsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include BillingTestHelper

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  test "choosing a plan creates a subscription waiting for checkout" do
    assert_difference -> { @team.billing_subscriptions.count }, 1 do
      choose_plan
    end

    subscription = @team.billing_subscriptions.sole
    assert_equal "initiated", subscription.status
    assert_equal "Billing::Stripe::Subscription", subscription.provider_subscription_type
    assert_equal @team, subscription.provider_subscription.team
    assert_equal [[Billing::HostedPrice.current.id, 1]], subscription.included_prices.pluck(:price_id, :quantity)
    assert_nil @team.current_billing_subscription
    assert_redirected_to checkout_account_billing_stripe_subscription_path(subscription.provider_subscription)
  end

  test "the plan picker submits a plan the create action accepts" do
    get new_account_team_billing_subscription_path(@team)

    assert_response :success
    assert_select "input[name='billing_subscription[included_prices_attributes][0][price_id]'][value='#{Billing::HostedPrice.current.id}']"
  end

  test "a new subscription's status, dates and provider details are set by the app" do
    choose_plan(
      status: "active",
      cycle_ends_at: "2099-01-01",
      provider_subscription_type: "Billing::External::Subscription",
      provider_subscription_attributes: {stripe_subscription_id: "sub_from_form", notes: "from form"}
    )

    subscription = @team.billing_subscriptions.sole
    assert_equal "initiated", subscription.status
    assert_nil subscription.cycle_ends_at
    assert_equal "Billing::Stripe::Subscription", subscription.provider_subscription_type
    assert_nil subscription.provider_subscription.stripe_subscription_id
    assert_nil @team.current_billing_subscription
  end

  test "a JSON body follows the same rules" do
    post account_team_billing_subscriptions_path(@team), headers: {"CONTENT_TYPE" => "application/json"}, params: {
      billing_subscription: {status: "active", included_prices_attributes: [{price_id: Billing::HostedPrice.current.id, quantity: 0}]}
    }.to_json

    subscription = @team.billing_subscriptions.sole
    assert_equal "initiated", subscription.status
    assert_equal [1], subscription.included_prices.pluck(:quantity)
  end

  test "the quantity comes from the price" do
    choose_plan(included_prices_attributes: {"0" => {price_id: Billing::HostedPrice.current.id, quantity: "0"}})

    assert_equal [1], @team.billing_subscriptions.sole.included_prices.pluck(:quantity)
  end

  test "a price that isn't in the catalog is not found" do
    assert_no_difference -> { Billing::Subscription.count } do
      choose_plan(included_prices_attributes: {"0" => {price_id: "no_such_price"}})
    end
    assert_response :not_found
  end

  test "an existing subscription isn't editable" do
    subscription = create_stripe_subscription(@team).generic_subscription

    patch account_billing_subscription_path(subscription), params: {
      billing_subscription: {status: "active", provider_subscription_attributes: {id: subscription.provider_subscription_id, stripe_subscription_id: "sub_from_form"}}
    }

    assert_equal "initiated", subscription.reload.status
    assert_nil subscription.provider_subscription.stripe_subscription_id
  end

  test "a provider subscription isn't editable directly" do
    subscription = create_stripe_subscription(@team)

    patch account_billing_stripe_subscription_path(subscription), params: {
      billing_stripe_subscription: {stripe_subscription_id: "sub_from_form"},
      subscription: {stripe_subscription_id: "sub_from_form"}
    }

    assert_nil subscription.reload.stripe_subscription_id
  end

  test "included prices are read-only" do
    subscription = create_stripe_subscription(@team).generic_subscription
    included_price = subscription.included_prices.create!(price_id: Billing::HostedPrice.current.id, quantity: 1)

    patch account_billing_subscriptions_included_price_path(included_price), params: {billing_subscriptions_included_price: {quantity: 0}}
    assert_equal 1, included_price.reload.quantity

    assert_no_difference -> { subscription.included_prices.count } do
      post account_billing_subscription_included_prices_path(subscription), params: {billing_subscriptions_included_price: {price_id: Billing::HostedPrice.current.id, quantity: 0}}
      delete account_billing_subscriptions_included_price_path(included_price)
    end
  end

  test "a checkout that hasn't been paid can still be canceled" do
    subscription = create_stripe_subscription(@team).generic_subscription

    delete account_billing_subscription_path(subscription)

    assert_redirected_to account_team_billing_subscriptions_path(@team)
    assert_not Billing::Subscription.exists?(subscription.id)
  end

  test "the team API ignores billing fields" do
    application = create(:platform_application, team: @team)
    token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, application: application, scopes: "read write delete", token: SecureRandom.hex)

    patch "/api/v1/teams/#{@team.id}", as: :json, headers: {"Authorization" => "Bearer #{token.token}"}, params: {
      team: {name: "Renamed", stripe_customer_id: "cus_from_api", billing_subscriptions_attributes: [{status: "active"}]}
    }

    assert_response :success
    assert_equal "Renamed", @team.reload.name
    assert_nil @team.stripe_customer_id
    assert_empty @team.billing_subscriptions
  end

  private

  def choose_plan(**attributes)
    post account_team_billing_subscriptions_path(@team), params: {
      billing_subscription: {included_prices_attributes: {"0" => {price_id: Billing::HostedPrice.current.id, quantity: "1"}}}.merge(attributes)
    }
  end
end
