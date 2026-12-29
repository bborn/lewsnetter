# Prepended to bullet_train-billing-stripe's
# Account::Billing::Stripe::SubscriptionsController (see config/initializers/stripe.rb).
module Billing::SavesCheckoutSession
  # The gem's action, plus saving the session's id. We need it to close the
  # checkout when the team is deleted, and Stripe can't look one up by our
  # record id.
  def checkout
    if @team.deleting?
      return redirect_to account_teams_path, alert: t("account.teams.deletion.in_progress")
    end

    session = ::Stripe::Checkout::Session.create(checkout_attributes, idempotency_key: checkout_idempotency_key)
    @subscription.remember_checkout_session(session.id)

    redirect_to session.url, allow_other_host: true
  end

  private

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

  # Stripe needs a new key when the attributes change, so it includes updated_at.
  def checkout_idempotency_key
    "#{t("application.name")}:subscription:#{@subscription.id}:#{@subscription.updated_at.to_i}"
  end
end
