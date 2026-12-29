# Runs every hour. Emails a team's admins when their card was declined, and
# again shortly before sending stops because of it.
class CardDeclinedJob < ApplicationJob
  queue_as :default

  def perform
    return unless billing_enabled?

    Billing::Subscription.where(status: "overdue").find_each { |subscription| tell_admins(subscription) }
  end

  private

  def tell_admins(subscription)
    team = subscription.team
    return unless (stops_at = team.sending_stops_at)

    notice = (stops_at <= Billing::GivesDeclinedCardTime::REMIND_BEFORE.from_now) ? 2 : 1
    return if subscription.overdue_notices >= notice

    team.billing_admins.filter_map(&:user).uniq.each do |user|
      CardDeclinedMailer.notice(team, user, stops_at).deliver_later
    end
    # Only for this declined card: it may have been paid meanwhile.
    Billing::Subscription.where(id: subscription.id, overdue_since: subscription.overdue_since).update_all(overdue_notices: notice)
  end
end
