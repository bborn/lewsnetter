# Emails a team's admins that their card was declined and when sending stops.
# Queued twice by Billing::GivesDeclinedCardTime; the second one does nothing
# when the subscription was paid or has ended by then.
class CardDeclinedJob < ApplicationJob
  discard_on ActiveJob::DeserializationError

  def perform(subscription, since)
    return unless subscription.overdue_since.to_i == since

    team = subscription.team
    return unless (stops_at = team.sending_stops_at)

    team.billing_admins.filter_map(&:user).uniq.each do |user|
      CardDeclinedMailer.notice(team, user, stops_at).deliver_later
    end
  end
end
