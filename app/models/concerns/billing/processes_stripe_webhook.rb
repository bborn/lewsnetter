# Prepended to bullet_train-billing-stripe's Webhooks::Incoming::StripeWebhook
# (see config/initializers/billing.rb).
#
# Webhook jobs aren't retried, so an event we can't apply raises and gets
# reported.
module Billing::ProcessesStripeWebhook
  class UnknownPrice < StandardError; end

  def process
    case type
    when "checkout.session.completed"
      link_checkout_session
    when "customer.subscription.created", "customer.subscription.updated"
      # The checkout isn't linked yet, or isn't ours. The gem raises.
      return super if topic.nil?

      use_current_state
      subscription = topic.generic_subscription
      status = Billing::SyncsCheckoutSession.status_for(subscription_status, object["cancel_at_period_end"])

      if status == "canceled"
        subscription.update!(status: status)
      elsif subscription.status == "canceled"
        # Stripe never restarts a canceled subscription, so this event is late.
      elsif status == "pending" && subscription.active?
        # The first payment came through, so this event is late.
      elsif !catalog_prices?
        apply_status_without_catalog_price(subscription, status)
      elsif status == "overdue"
        # The gem would say "canceling" if it's also set to cancel.
        subscription.update!(status: status)
        topic.update_included_prices(object.dig("items", "data"))
      else
        super
      end
    else
      super
    end
  end

  def object = @current_state || super

  private

  # Events can arrive in any order, so this uses what Stripe says now. When
  # Stripe doesn't answer, the event's own copy has to do: the job isn't retried.
  def use_current_state
    @current_state = JSON.parse(::Stripe::Subscription.retrieve(topic_id).to_json)
  rescue ::Stripe::StripeError => error
    Rails.logger.warn("[stripe] used #{type}'s own copy of #{topic_id}: #{error.class}")
  end

  # Stripe may send the subscription's own events before this one, when there's
  # no linked record to apply them to, so this also copies its current state.
  def link_checkout_session
    checkout_session = ::Stripe::Checkout::Session.construct_from(object)
    subscription = Billing::Stripe::Subscription.find_by(id: checkout_session.client_reference_id)

    case subscription&.link_checkout_session(checkout_session)
    when nil, :not_matched
      Rails.logger.warn("[stripe] checkout session #{checkout_session.id} doesn't match a subscription here")
    when :unknown_price
      # The gem's Stripe idempotency key is built from updated_at. A new one
      # lets the customer open a new checkout.
      subscription.touch
      raise_unknown_price
    end
  end

  def catalog_prices?
    Billing::SyncsCheckoutSession.catalog_prices?((object.dig("items", "data") || []).map { |item| item.dig("price", "id") })
  end

  # Only catalog prices start a subscription. One that's already running still
  # follows Stripe.
  def apply_status_without_catalog_price(subscription, status)
    raise_unknown_price unless Billing::Subscription.active.exists?(subscription.id)

    subscription.update!(status: status) if subscription.active? || %w[pending trialing active].exclude?(status)
  end

  def raise_unknown_price
    raise UnknownPrice, "#{type} #{topic_id} has a price that isn't in config/models/billing/products.yml"
  end
end
