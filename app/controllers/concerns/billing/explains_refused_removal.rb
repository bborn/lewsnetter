# Prepended to bullet_train-billing's Account::Billing::SubscriptionsController
# (see config/initializers/billing.rb).
module Billing::ExplainsRefusedRemoval
  # The gem's action, plus the reason when it's refused.
  def destroy
    respond_to do |format|
      if @subscription.destroy
        format.html { redirect_to [:account, @team, :billing_subscriptions], notice: t("billing/subscriptions.notifications.destroyed") }
        format.json { head :no_content }
      else
        format.html { redirect_to [:account, @team, :billing_subscriptions], alert: @subscription.errors.full_messages.to_sentence }
        format.json { render json: @subscription.errors, status: :unprocessable_entity }
      end
    end
  end
end
