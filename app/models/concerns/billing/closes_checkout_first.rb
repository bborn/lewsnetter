# Prepended to bullet_train-billing's Billing::Subscription (see
# config/initializers/billing.rb).
#
# Closes a subscription's Stripe checkout before the subscription is removed.
module Billing::ClosesCheckoutFirst
  def self.prepended(model)
    # A checkout may have been opened or paid while Stripe was answering.
    model.before_destroy(prepend: true) do
      if @checkout&.changed?
        errors.add(:base, :checkout_not_closed)
        throw :abort
      end
    end
  end

  # Teams::Deletion does this for the whole team, before it gets here.
  def destroy
    return super if destroyed_by_association || !provider_subscription.is_a?(Billing::Stripe::Subscription)
    close_checkout && super
  end

  private

  def close_checkout
    @checkout = Billing::CancelTeamSubscriptions.new(team, row: provider_subscription)
    @checkout.close_checkouts
    true
  rescue Billing::CancelTeamSubscriptions::StillCharging
    errors.add(:base, :already_paid)
    false
  rescue => error
    Rails.logger.error("[billing] subscription #{id} not removed, couldn't close its checkout: #{error.class}: #{error.message}")
    Sentry.capture_exception(error)
    errors.add(:base, :checkout_not_closed)
    false
  end
end
