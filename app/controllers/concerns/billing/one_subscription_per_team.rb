# Prepended to bullet_train-billing's Account::Billing::SubscriptionsController
# (see config/initializers/billing.rb).
#
# Checks when the plan is submitted. Checkout has its own check
# (Billing::SavesCheckoutSession).
module Billing::OneSubscriptionPerTeam
  def self.prepended(controller)
    controller.before_action :require_no_subscription, only: :create
  end

  private

  def require_no_subscription
    return unless @team.subscription?

    message = t("billing/stripe/subscriptions.notifications.already_subscribed")
    respond_to do |format|
      format.html { redirect_to [:account, @team, :billing_subscriptions], alert: message }
      format.json { render json: {base: [message]}, status: :unprocessable_entity }
    end
  end
end
