# Prepended to Billing::Stripe::Subscription (see config/initializers/stripe.rb).
module Billing::ChargesHostedPrice
  # What Stripe Checkout charges. Read from the config, not from the saved
  # included prices, because team admins can edit those rows.
  def stripe_items
    price = Billing::HostedPrice.current
    [{plan: Billing::Stripe::PriceAdapter.new(price).stripe_price_id, quantity: price.calculate_quantity(team)}]
  end

  # Brings the saved included prices in line with what checkout will charge.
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
