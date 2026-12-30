# Prepended to bullet_train-billing-stripe's Billing::Stripe::Subscription
# (see config/initializers/billing.rb).
module Billing::SyncsCheckoutSession
  # Stripe's statuses in our words, the same way the gem's webhook maps them.
  STATUSES = {
    "incomplete" => "pending",
    "incomplete_expired" => "canceled",
    "trialing" => "trialing",
    "active" => "active",
    "past_due" => "overdue",
    "unpaid" => "overdue",
    "canceled" => "canceled"
  }.freeze

  # Of a Stripe subscription, or the hash of one. Overdue wins over canceling:
  # that month isn't paid either.
  def self.status_of(stripe_subscription)
    status = STATUSES[stripe_subscription["status"]]
    # Stripe's customer portal sets the date and leaves the other one false.
    ends = stripe_subscription["cancel_at_period_end"] || stripe_subscription["cancel_at"]
    (ends && %w[canceled overdue].exclude?(status)) ? "canceling" : status
  end

  # Every price in config/models/billing/products.yml counts, including retired
  # ones that existing subscriptions still pay.
  def self.catalog_prices?(stripe_price_ids)
    stripe_price_ids.present? && stripe_price_ids.all? do |id|
      id.present? && Billing::Stripe::PriceAdapter.find_by_stripe_price_id(id)
    end
  end

  # Both methods below return what happened:
  #   :not_matched    the session isn't for this subscription; nothing is saved
  #   :unknown_price  its price isn't in the catalog; nothing is saved
  #   :waiting        the payment isn't finished, so the webhooks will tell us
  #   :updated        something was saved
  #   :unchanged      everything was already up to date

  # For the return page: copies a finished checkout onto this subscription
  # without waiting for Stripe's events.
  def refresh_from_checkout_session(checkout_session)
    return :not_matched unless checkout_session_matches?(checkout_session)
    return (generic_subscription.active? ? :unchanged : :waiting) if checkout_session.payment_status == "unpaid"

    copy_from_stripe(checkout_session, ::Stripe::Subscription.retrieve(checkout_session.subscription))
  end

  # For the webhook: the same, and an unfinished payment is linked too, so its
  # later events find this record.
  def link_checkout_session(checkout_session)
    return :not_matched unless checkout_session_matches?(checkout_session)

    begin
      stripe_subscription = ::Stripe::Subscription.retrieve(checkout_session.subscription)
    rescue ::Stripe::StripeError
      # The job isn't retried. Keep the link so later events can catch up, but
      # without its price only when this record opened the checkout: another
      # product on the Stripe account may use the same number.
      update!(stripe_subscription_id: checkout_session.subscription) if checkout_session_ids.include?(checkout_session.id)
      raise
    end

    return copy_from_stripe(checkout_session, stripe_subscription) unless checkout_session.payment_status == "unpaid"
    return :unknown_price unless catalog_subscription?(stripe_subscription)

    update!(stripe_subscription_id: stripe_subscription.id)
    :waiting
  end

  # For CardDeclinedJob: events can get lost.
  def refresh_status
    before = generic_subscription.reload.updated_at
    current = ::Stripe::Subscription.retrieve(stripe_subscription_id)
    generic_subscription.with_lock do
      # An event came in meanwhile, and it knows better.
      next unless generic_subscription.updated_at == before
      generic_subscription.update!(status: Billing::SyncsCheckoutSession.status_of(current))
    end
  rescue ::Stripe::InvalidRequestError => error
    raise unless error.code == "resource_missing"
  end

  private

  def copy_from_stripe(checkout_session, stripe_subscription)
    return :unknown_price unless catalog_subscription?(stripe_subscription)

    status = Billing::SyncsCheckoutSession.status_of(stripe_subscription)
    self.stripe_subscription_id = stripe_subscription.id
    generic_subscription.assign_attributes({status: status, cycle_ends_at: cycle_end(stripe_subscription)}.compact)
    team.stripe_customer_id = checkout_session.customer

    return :unchanged unless [self, generic_subscription, team].any?(&:changed?)

    transaction do
      save!
      generic_subscription.save!
      # An unrelated invalid team setting mustn't lose the customer.
      team.save!(validate: false)
    end
    :updated
  end

  def catalog_subscription?(stripe_subscription)
    Billing::SyncsCheckoutSession.catalog_prices?(stripe_subscription.items.data.map { |item| item.price.id })
  end

  # Our checkout puts this record's id on the session, and reuses the team's
  # Stripe customer when it has one. One record follows one Stripe subscription.
  def checkout_session_matches?(checkout_session)
    return false unless persisted? && checkout_session
    return false unless checkout_session.mode == "subscription" && checkout_session.payment_link.blank?
    return false unless checkout_session.client_reference_id == id.to_s
    return false unless checkout_session.subscription.present?
    return false unless stripe_subscription_id.blank? || stripe_subscription_id == checkout_session.subscription

    team.stripe_customer_id.blank? || team.stripe_customer_id == checkout_session.customer
  end

  # Newer Stripe API versions keep the period on the subscription's items.
  # https://docs.stripe.com/changelog/basil/2025-03-31/deprecate-subscription-current-period-start-and-end
  def cycle_end(stripe_subscription)
    period = stripe_subscription.respond_to?(:current_period_end) ? stripe_subscription : stripe_subscription.items.data.first
    Time.zone.at(period.current_period_end)
  end
end
