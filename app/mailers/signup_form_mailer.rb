# Tells a team's admins that a sign-up form needs them. Goes out through the
# system mailer. What visitors get is Signups::ConfirmationEmail.
#
# Only to a verified address, like the other emails about a team. Nothing a
# visitor typed is in it.
class SignupFormMailer < ApplicationMailer
  def full(form, user) = tell(form, user, "Your form \"#{form.name}\" is turning people away")

  def closed_for_bounces(form, user) = tell(form, user, "Your form \"#{form.name}\" is closed")

  def closed_for_complaints(form, user) = tell(form, user, "Your form \"#{form.name}\" is closed")

  private

  def tell(form, user, subject)
    return unless user.email_verified?

    @form = form
    mail(to: user.email, subject: subject)
  end
end
