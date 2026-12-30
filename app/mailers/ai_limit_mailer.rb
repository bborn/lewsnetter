# Tells whoever runs the app that a monthly AI limit is close or reached.
# `team` is nil for the limit all teams share.
class AILimitMailer < ApplicationMailer
  def reached(percent, team, to)
    @who = team ? "The team #{team.name}" : "All teams together"
    @percent = percent
    @team = team
    mail(to: to, subject: "#{@who} used #{percent}% of this month's AI")
  end
end
