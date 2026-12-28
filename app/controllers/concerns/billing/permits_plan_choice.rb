# Prepended to bullet_train-billing's Account::Billing::SubscriptionsController
# (see config/initializers/billing.rb).
#
# The plan picker chooses a price. Everything else about a subscription is set
# by the app: the provider comes from configuration, the quantity from the
# price, and the status and billing dates from Stripe.
module Billing::PermitsPlanChoice
  private

  def subscription_params
    choices = params.require(:billing_subscription).permit(included_prices_attributes: [:price_id])[:included_prices_attributes]
    choices = choices.values if choices.respond_to?(:values)

    {
      provider_subscription_type: ENV["BILLING_DEFAULT_SUBSCRIPTION"].presence || "Billing::Stripe::Subscription",
      included_prices_attributes: Array(choices).map { |choice| included_price_attributes(choice[:price_id]) }
    }
  end

  def included_price_attributes(price_id)
    price = Billing::Price.find_by(id: price_id)
    raise ActiveRecord::RecordNotFound, "Couldn't find Billing::Price" unless price

    {price_id: price.id, quantity: price.calculate_quantity(@team)}
  end
end
