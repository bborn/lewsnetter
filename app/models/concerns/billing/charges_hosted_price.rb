# Included into Billing::Stripe::Subscription (see config/initializers/stripe.rb).
module Billing::ChargesHostedPrice
  # Makes the price on sale the only item this subscription will check out with.
  def use_hosted_price!
    price = Billing::HostedPrice.current
    wanted = [[price.id, price.calculate_quantity(team)]]
    return if generic_subscription.included_prices.pluck(:price_id, :quantity) == wanted

    transaction do
      generic_subscription.included_prices.destroy_all
      wanted.each { |price_id, quantity| generic_subscription.included_prices.create!(price_id:, quantity:) }
      # The gem's Stripe idempotency key is built from updated_at, and Stripe
      # rejects a reused key when the items changed.
      touch
    end
  end
end
