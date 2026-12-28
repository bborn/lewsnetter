# Prepended to bullet_train-billing-stripe's
# Account::Billing::Stripe::SubscriptionsController
# (see config/initializers/billing.rb).
module Billing::MatchesCheckoutToSubscription
  # Where Stripe sends the customer after checkout. Loading it again is fine:
  # it copies whatever Stripe says about the subscription right now.
  def refresh
    if @subscription.refresh_from_checkout_session(retrieve_checkout_session)
      redirect_to [:account, @team], notice: t("billing/stripe/subscriptions.notifications.refreshed")
    else
      redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.checkout_not_matched")
    end
  end

  # Stripe needs a customer to open the portal for. A team gets one when it
  # returns here from its first paid checkout.
  def portal
    return super if @team.stripe_customer_id.present?

    redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.no_customer")
  end

  private

  def retrieve_checkout_session
    session_id = params[:session_id]
    return unless session_id.is_a?(String) && session_id.start_with?("cs_")

    ::Stripe::Checkout::Session.retrieve(session_id)
  rescue ::Stripe::InvalidRequestError => error
    Rails.logger.warn("[stripe] checkout session not retrieved: #{error.message}")
    nil
  end
end
