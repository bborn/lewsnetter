# Prepended to Webhooks::Incoming::StripeWebhook (see config/initializers/stripe.rb).
#
# Stripe's events about AI packs. They only say which payment to look at:
# AI::Purchase#sync asks Stripe how it stands.
module AI::PurchaseEvents
  # Somebody paid for a pack we have no record of. Needs a person.
  class UnknownPurchase < StandardError; end

  def process
    purchase = ai_purchase
    if purchase
      # The hourly job tries again if this doesn't work out.
      purchase.update_columns(check_at: Time.current)
      purchase.sync
    elsif type == "checkout.session.completed" && object.dig("metadata", "ai_purchase")
      raise UnknownPurchase, "checkout #{topic_id} is for AI purchase #{object.dig("metadata", "ai_purchase")}, which isn't here"
    else
      super
    end
  end

  private

  # A refund or dispute that comes before its payment finds nothing here, and
  # needn't: the payment's own event sees it too.
  def ai_purchase
    case type
    when "checkout.session.completed"
      AI::Purchase.find_by(checkout_session_id: topic_id) if topic_id
    when /\Acharge\.(refund|dispute)/
      AI::Purchase.find_by(payment_intent_id: object["payment_intent"]) if object["payment_intent"]
    end
  end
end
