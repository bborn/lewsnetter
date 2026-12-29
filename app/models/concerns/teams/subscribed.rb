# Who looks after a team's subscription, and whether it can start another one.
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

  private

  def subscription_statuses = Billing::Subscription.where(team_id: id).pluck(:status)
end
