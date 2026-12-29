# Prepended to bullet_train-billing-stripe's
# Account::Billing::Stripe::SubscriptionsController
# (see config/initializers/billing.rb).
module Billing::MatchesCheckoutToSubscription
  def self.prepended(controller)
    controller.before_action :require_new_checkout, only: :checkout
  end

  # Where Stripe sends the customer after checkout. Loading it again is fine:
  # it copies whatever Stripe says about the subscription right now.
  def refresh
    result = @subscription.refresh_from_checkout_session(retrieve_checkout_session)

    case result
    when :not_matched, :unknown_price
      redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.checkout_not_matched")
    when :waiting
      redirect_to [:account, @team], notice: t("billing/stripe/subscriptions.notifications.checkout_waiting")
    when :updated
      redirect_to [:account, @team], notice: t("billing/stripe/subscriptions.notifications.refreshed")
    else
      redirect_to [:account, @team], notice: t("billing/stripe/subscriptions.notifications.up_to_date")
    end
  end

  # Stripe needs a customer to open the portal for. A team gets one from its
  # first finished checkout.
  def portal
    return super if @team.stripe_customer_id.present?

    redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.no_customer")
  end

  private

  # A record follows one Stripe subscription, so a payment for a second one
  # would have nowhere to go.
  def require_new_checkout
    return if @subscription.stripe_subscription_id.blank?

    redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.already_checked_out")
  end

  def retrieve_checkout_session
    session_id = params[:session_id]
    return unless session_id.is_a?(String) && session_id.start_with?("cs_")

    ::Stripe::Checkout::Session.retrieve(session_id)
  rescue ::Stripe::InvalidRequestError => error
    Rails.logger.warn("[stripe] checkout session not retrieved: #{error.message}")
    nil
  end
end
