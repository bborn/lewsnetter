# Tells a team about its campaigns. Goes out through the system mailer, like
# EmailVerificationMailer. The campaigns themselves go through SesSender.
class CampaignMailer < ApplicationMailer
  # A campaign was due but couldn't go out (Campaign#tell_admins_not_sent).
  # Only to a verified address, checked here because it can change while the
  # email waits: it has the campaign's subject in it and is sent from our own
  # address.
  def not_sent(campaign, user, reason, due_at)
    return unless user.email_verified?

    @campaign = campaign
    @reason = reason
    @due_at = due_at.in_time_zone(user.time_zone.presence || campaign.team.time_zone.presence || "UTC")
    @some_sent = campaign.deliveries.exists?
    @url = account_campaign_url(campaign)
    @name = campaign.display_subject.squish.truncate(80)
    mail(to: user.email, subject: "Not sent: #{@name}")
  end
end
