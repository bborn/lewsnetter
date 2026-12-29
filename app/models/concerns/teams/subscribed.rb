# Who looks after a team's subscription, whether it can start another one, and
# whether it pays for sending.
module Teams::Subscribed
  extend ActiveSupport::Concern

  # Admins who can look after a subscription. Connected apps are admins too, but
  # they can't, and neither can someone who hasn't accepted an invitation yet.
  def billing_admins
    memberships.current.where(platform_agent: [false, nil]).select(&:admin?)
  end

  # In Ruby and not SQL: a paused subscription has no status, and `where.not`
  # leaves those out.
  def subscription? = subscription_statuses.any? { |status| status != "canceled" }

  # Past its checkout, so there's nothing left to pay for on another one.
  def checked_out? = subscription_statuses.any? { |status| %w[initiated canceled].exclude?(status) }

  # Sending needs a subscription where billing is on. Asked before every batch
  # of a campaign, every sequence email and every test (CampaignSendCheck).
  def sending_paid_for?
    !billing_enabled? || paying_subscriptions.any? || billing_exempt?
  end

  # When sending stops because of a declined card. Nil when it doesn't.
  def sending_stops_at
    paying = billing_enabled? ? paying_subscriptions : []
    times = paying.map(&:sending_stops_at)
    times.max if times.any? && times.all? && !billing_exempt?
  end

  # Stripe gave up on the card, so a new card won't help: they have to
  # subscribe again.
  def subscribe_again? = sending_stops_at.present? && !checked_out?

  private

  def paying_subscriptions = Billing::Subscription.where(team_id: id).select(&:pays_for_sending?)

  def subscription_statuses = Billing::Subscription.where(team_id: id).pluck(:status)
end
