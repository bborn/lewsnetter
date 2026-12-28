# Prepended to bullet_train-billing-stripe's Billing::Stripe::Subscription
# (see config/initializers/billing.rb).
module Billing::SyncsCheckoutSession
  # Stripe's statuses in our words, the same way StripeWebhook maps them.
  STATUSES = {
    "incomplete" => "pending",
    "incomplete_expired" => "canceled",
    "trialing" => "trialing",
    "active" => "active",
    "past_due" => "overdue",
    "unpaid" => "overdue",
    "canceled" => "canceled"
  }.freeze

  # Copies a finished checkout onto this subscription without waiting for the
  # webhook. Returns false when the session isn't for this subscription.
  def refresh_from_checkout_session(checkout_session)
    return false unless checkout_session_matches?(checkout_session)
    # Trials and unfinished payments are left to the webhooks.
    return true unless checkout_session.payment_status == "paid"

    stripe_subscription = ::Stripe::Subscription.retrieve(checkout_session.subscription)
    status = status_from_stripe(stripe_subscription)
    # An earlier checkout, since replaced by another one.
    return true if status == "canceled" && stripe_subscription_id.present? && stripe_subscription_id != stripe_subscription.id

    transaction do
      update!(stripe_subscription_id: stripe_subscription.id)
      generic_subscription.update!({status: status, cycle_ends_at: cycle_end(stripe_subscription)}.compact)
      # Skips validations: an unrelated invalid team setting mustn't lose the customer.
      team.update_attribute(:stripe_customer_id, checkout_session.customer) if team.stripe_customer_id.blank?
    end

    true
  end

  private

  # Our checkout puts this record's id on the session, and reuses the team's
  # Stripe customer when it has one.
  def checkout_session_matches?(checkout_session)
    return false unless persisted? && checkout_session
    return false unless checkout_session.mode == "subscription"
    return false unless checkout_session.client_reference_id == id.to_s

    team.stripe_customer_id.blank? || team.stripe_customer_id == checkout_session.customer
  end

  def status_from_stripe(stripe_subscription)
    status = STATUSES[stripe_subscription.status]
    return "canceling" if stripe_subscription.cancel_at_period_end && status != "canceled"

    status
  end

  # Newer Stripe API versions keep the period on the subscription's items.
  # https://docs.stripe.com/changelog/basil/2025-03-31/deprecate-subscription-current-period-start-and-end
  def cycle_end(stripe_subscription)
    period = stripe_subscription.respond_to?(:current_period_end) ? stripe_subscription : stripe_subscription.items.data.first
    Time.zone.at(period.current_period_end)
  end
end
