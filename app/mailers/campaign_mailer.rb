# Tells a team about its campaigns. Goes out through the system mailer, like
# EmailVerificationMailer. The campaigns themselves go through SesSender.
class CampaignMailer < ApplicationMailer
  # A campaign was due but couldn't go out (Campaign#tell_admins_not_sent).
  def not_sent(campaign, user, reason, due_at)
    @campaign = campaign
    @reason = reason
    @due_at = due_at.in_time_zone(user.time_zone.presence || campaign.team.time_zone.presence || "UTC")
    @url = account_campaign_url(campaign)
    @name = campaign.subject.to_s.squish.truncate(80)
    mail(to: user.email, subject: "Not sent: #{@name}")
  end
end
