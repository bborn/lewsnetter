require "test_helper"

class Billing::HostedPriceTest < ActiveSupport::TestCase
  test "the plan on sale is $19 a month and is the one the plan picker highlights" do
    price = Billing::HostedPrice.current

    assert_equal ["pro_monthly_2027", 1900, "month"], [price.id, price.amount, price.interval]
    assert_equal 19, Billing::HostedPrice.dollars
    assert_equal [price], Billing::Price.all.select(&:highlight?)
  end

  test "a webhook for a subscription bought at the retired price still finds it" do
    key = "STRIPE_PRODUCT_PRO_MONTHLY_2026_PRICE_ID"
    original = ENV[key]
    ENV[key] = "price_retired"
    subscription = pending_subscription("pro_monthly_2026")

    subscription.update_included_prices([{"price" => {"id" => "price_retired"}, "quantity" => 1}])

    included = subscription.generic_subscription.included_prices.reload.sole
    assert_equal "pro_monthly_2026", included.price_id
    assert_equal "Pro", included.price.product.label_string
  ensure
    ENV[key] = original
  end

  test "use_hosted_price! replaces whatever was picked with one unit of the plan on sale" do
    [["pro_monthly_2026", 1], ["no_such_price", 1], ["pro_monthly_2027", 0]].each do |price_id, quantity|
      subscription = pending_subscription(price_id, quantity:)
      subscription.update_column(:updated_at, 1.day.ago)

      subscription.use_hosted_price!

      assert_equal [["pro_monthly_2027", 1]], subscription.generic_subscription.included_prices.reload.pluck(:price_id, :quantity)
      assert_operator subscription.updated_at, :>, 1.minute.ago, "a changed checkout needs a new Stripe idempotency key"
    end
  end

  test "checkout items ignore an included price edited after use_hosted_price! ran" do
    key = "STRIPE_PRODUCT_PRO_MONTHLY_2027_PRICE_ID"
    original = ENV[key]
    ENV[key] = "price_on_sale"
    subscription = pending_subscription("pro_monthly_2026", quantity: 5)

    assert_equal [{plan: "price_on_sale", quantity: 1}], subscription.stripe_items
  ensure
    ENV[key] = original
  end

  test "use_hosted_price! leaves a checkout already at the current price alone" do
    subscription = pending_subscription("pro_monthly_2027")

    assert_no_changes -> { [subscription.reload.updated_at, subscription.generic_subscription.included_prices.ids] } do
      subscription.use_hosted_price!
    end
  end

  private

  def pending_subscription(price_id, quantity: 1)
    team = create(:team)
    create(:billing_stripe_subscription, team:).tap do |subscription|
      generic = create(:billing_subscription, team:, provider_subscription: subscription, status: "initiated")
      generic.included_prices.create!(price_id:, quantity:)
      subscription.reload
    end
  end
end
