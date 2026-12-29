# Prepended to bullet_train-billing-stripe's
# Account::Billing::Stripe::SubscriptionsController (see config/initializers/stripe.rb).
module Billing::SavesCheckoutSession
  # The gem's action, plus:
  # - a team can only have one subscription, and one checkout that can be paid
  # - the session's id is saved. We need it to close the checkout, and Stripe
  #   can't look one up by our record id.
  def checkout
    if @team.deleting?
      return redirect_to account_teams_path, alert: t("account.teams.deletion.in_progress")
    end
    return refuse_checkout(:already_subscribed) if @team.checked_out?

    # Asks Stripe too, in case one was paid and we haven't heard yet.
    billing = Billing::CancelTeamSubscriptions.new(@team)
    billing.close_checkouts
    @subscription.reload

    session = ::Stripe::Checkout::Session.create(checkout_attributes, idempotency_key: checkout_idempotency_key)
    return redirect_to(session.url, allow_other_host: true) if save_checkout_session(session.id, billing)

    ::Stripe::Checkout::Session.expire(session.id)
    checkout_not_opened
  rescue Billing::CancelTeamSubscriptions::StillCharging
    refuse_checkout(:already_subscribed)
  rescue ::Stripe::StripeError, Billing::CancelTeamSubscriptions::TookTooLong => error
    Rails.logger.error("[billing] team #{@team.id} checkout not opened: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
    checkout_not_opened
  end

  private

  def refuse_checkout(reason)
    redirect_to [:account, @team, :billing_subscriptions], alert: t("billing/stripe/subscriptions.notifications.#{reason}")
  end

  # The next try needs a new Stripe idempotency key. With the same one, it would
  # get the checkout we just closed, or the same error.
  def checkout_not_opened
    @subscription.touch
    refuse_checkout(:checkout_not_opened)
  end

  # False when another checkout was opened or paid while Stripe made this one,
  # or when nobody is left to manage it. A double click gets the same session.
  def save_checkout_session(session_id, billing)
    @subscription.with_lock do
      next true if @subscription.checkout_session_ids.include?(session_id)
      next false if billing.changed? || @team.billing_admins.none?
      @subscription.remember_checkout_session(session_id)
      true
    end
  end

  def checkout_attributes
    prices = @subscription.generic_subscription.included_prices.map(&:price)
    trial_days = prices.filter_map(&:trial_days).max

    {
      payment_method_types: ["card"],
      subscription_data: {
        items: @subscription.stripe_items,
        trial_settings: {end_behavior: {missing_payment_method: "cancel"}},
        trial_period_days: trial_days
      }.compact,
      customer: @team.stripe_customer_id,
      client_reference_id: @subscription.id,
      success_url: CGI.unescape(url_for([:refresh, :account, @subscription, session_id: "{CHECKOUT_SESSION_ID}"])),
      cancel_url: url_for([:account, @subscription.generic_subscription]),
      allow_promotion_codes: prices.any?(&:allow_promotion_codes),
      payment_method_collection: "if_required",
      tax_id_collection: {enabled: true}
    }.merge(@team.stripe_customer_id ? {customer_update: {name: "auto", address: "auto"}} : {customer_email: current_membership.email})
  end

  # Stripe needs a new key when the attributes change or the last checkout can't
  # be used. To the microsecond, because both can happen within a second.
  def checkout_idempotency_key
    "#{t("application.name")}:subscription:#{@subscription.id}:#{@subscription.updated_at.iso8601(6)}"
  end
end
