# Prepended to Webhooks::Incoming::StripeWebhook (see config/initializers/stripe.rb).
#
# The Stripe account can have other products on it, and who buys those is none of
# our business. Losing a message of our own is worse than keeping a stranger's,
# so this only says no when it's sure.
module Billing::KnowsOwnStripeMessages
  def about_us?
    return true if mentions_us?(data["data"])

    case type
    when "checkout.session.completed"
      # Our checkouts have the id of a subscription record on them. Other
      # products can do the same.
      object["subscription"].present? && numeric_reference? && ours_at_stripe?(::Stripe::Subscription, object["subscription"])
    when /\Acharge\.(refund|dispute)\./
      # These don't say whose payment it was. It may not be saved here yet.
      ours_at_stripe?(::Stripe::Charge, object["charge"])
    else
      # A new customer's first subscription events have our price on them. We do
      # nothing with other types.
      false
    end
  end

  # Says so when a message was skipped, with nothing about the person.
  #
  # A checkout can have the id of a record here and a price we don't know. That
  # is another product that counts the same way, or a customer of ours whose
  # plan is missing from products.yml. Somebody has to look. Stripe can send the
  # message again for 30 days.
  def report_skipped
    skipped = "[stripe] skipped #{type} #{data["id"]}: not about us"
    return Rails.logger.info(skipped) unless type == "checkout.session.completed" && numeric_reference?
    return Rails.logger.warn(skipped) unless @at_stripe && Billing::Stripe::Subscription.exists?(id: object["client_reference_id"])

    price = Array(@at_stripe.dig("items", "data")).filter_map { it.dig("price", "id") }.join(", ")
    Rails.logger.error("#{skipped}, or its price #{price} is missing from products.yml")
    Sentry.capture_message("Skipped a Stripe checkout with the id of a subscription here and an unknown price", level: :error, extra: {type:, event: data["id"], price:})
  end

  private

  def numeric_reference? = object["client_reference_id"].to_s.match?(/\A\d+\z/)

  # Looks at every value, because Stripe moves ids around between versions.
  def mentions_us?(content)
    return true if content.dig("object", "metadata", "ai_purchase")

    values = strings(content).uniq
    return true if (values & own_price_ids).any?

    ids = values.grep(/\A[a-z]+_\w+\z/)
    Team.exists?(stripe_customer_id: ids) ||
      Billing::Stripe::Subscription.exists?(stripe_subscription_id: ids) ||
      Billing::Stripe::Subscription.where("EXISTS (SELECT 1 FROM json_each(checkout_session_ids) WHERE value IN (?))", ids).exists? ||
      AI::Purchase.where(checkout_session_id: ids).or(AI::Purchase.where(payment_intent_id: ids)).exists?
  end

  def ours_at_stripe?(kind, id)
    @at_stripe = JSON.parse(kind.retrieve(id).to_json)
    mentions_us?("object" => @at_stripe)
  rescue ::Stripe::StripeError
    true
  end

  def own_price_ids = Billing::Price.all.filter_map { |price| Billing::Stripe::PriceAdapter.new(price).stripe_price_id.presence }

  def strings(value)
    case value
    when Hash then value.values.flat_map { strings(it) }
    when Array then value.flat_map { strings(it) }
    when String then [value]
    else []
    end
  end
end
