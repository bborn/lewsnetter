# Prepended to Webhooks::Incoming::StripeWebhook (see config/initializers/stripe.rb).
#
# Events can arrive after a team and its billing rows were deleted. The gem
# raises NoMethodError on the missing row whether that matters or not. What
# matters is whether Stripe is still charging someone we have no record of.
module Billing::ChecksUnknownSubscriptions
  # Somebody finished a checkout for a record that is gone, so they're paying
  # for a deleted team. Always needs a person.
  class PaidForDeletedRecord < StandardError; end

  # Also raised for a normal sign-up, when Stripe sends the subscription's own
  # events before the checkout's. The checkout's event then finds the record.
  class UnknownSubscription < StandardError; end

  def process
    return super unless record_missing?

    id = checkout? ? object["subscription"] : topic_id
    subscription = current_subscription(id)
    status = subscription&.status
    if status.nil? || Billing::CancelTeamSubscriptions::ENDED.include?(status)
      Rails.logger.info("[stripe] ignored #{type} for #{id.inspect}: no record here, and it isn't running")
    elsif !checkout? && sells_something_else?(subscription)
      Rails.logger.info("[stripe] ignored #{type} for #{id.inspect}: no record here, and none of our prices")
    else
      raise checkout? ? PaidForDeletedRecord : UnknownSubscription, "#{type}: Stripe subscription #{id} is #{status}, but there's no record of it here"
    end
  end

  private

  def checkout? = type == "checkout.session.completed"

  def record_missing?
    case type
    when "checkout.session.completed"
      reference = object["client_reference_id"]
      reference.present? && !Billing::Stripe::Subscription.exists?(id: reference)
    when "customer.subscription.created", "customer.subscription.updated", "customer.subscription.deleted"
      topic.nil?
    end
  end

  # The Stripe account can have other products on it.
  def sells_something_else?(subscription)
    prices = (subscription.to_hash.dig(:items, :data) || []).map { |item| item.dig(:price, :id) }
    prices.any? && prices.none? { |id| Billing::Stripe::PriceAdapter.find_by_stripe_price_id(id) }
  end

  # Not the event's copy: it may be old by now. Nil when there's nothing.
  def current_subscription(id)
    ::Stripe::Subscription.retrieve(id) if id.present?
  rescue ::Stripe::InvalidRequestError => error
    raise unless error.code == "resource_missing"
  end
end
