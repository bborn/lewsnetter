# Goes out through the system mailer, like EmailVerificationMailer.
class CardDeclinedMailer < ApplicationMailer
  # Only to a verified address: the team's name is in it.
  def notice(team, user, stops_at)
    return unless user.email_verified?

    @team = team
    @stops_at = stops_at.in_time_zone(user.time_zone.presence || team.time_zone.presence || "UTC")
    @soon = @stops_at <= Billing::GivesDeclinedCardTime::REMIND_BEFORE.from_now
    @ended = team.subscribe_again?
    @url = account_team_billing_subscriptions_url(team)
    mail(to: user.email, subject: @soon ? "Sending stops on #{l(@stops_at, format: "%B %-d")}" : "Your card was declined")
  end
end
