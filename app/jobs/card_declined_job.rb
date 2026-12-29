# Runs every hour. Emails a team's admins when their card was declined, and
# again shortly before sending stops because of it.
class CardDeclinedJob < ApplicationJob
  queue_as :default

  def perform
    return unless billing_enabled?

    overdue = Billing::Subscription.where(status: "overdue")
    canceled = Billing::Subscription.where(status: "canceled", overdue_since: Billing::GivesDeclinedCardTime::GRACE.ago..)
    overdue.or(canceled).find_each do |subscription|
      # It may be paid, and the event got lost. Saving also starts its time if
      # nothing has yet.
      subscription.provider_subscription.try(:refresh_status)
      subscription.reload.save!
      tell_admins(subscription)
    rescue => error
      # The next hour tries again.
      Sentry.capture_exception(error)
    end
  end

  private

  def tell_admins(subscription)
    team = subscription.team
    return unless (stops_at = team.sending_stops_at)

    notice = (stops_at <= Billing::GivesDeclinedCardTime::REMIND_BEFORE.from_now) ? 2 : 1
    return if subscription.overdue_notices >= notice

    admins = team.billing_admins.filter_map(&:user).uniq.select(&:email_verified?)
    return if admins.empty?

    admins.each do |user|
      CardDeclinedMailer.notice(team, user, stops_at).deliver_later
    end
    # Only for this declined card: it may have been paid meanwhile.
    Billing::Subscription.where(id: subscription.id, overdue_since: subscription.overdue_since).update_all(overdue_notices: notice)
  end
end
