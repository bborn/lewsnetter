# Tells a team's admins that a sign-up form needs them. Goes out through the
# system mailer. What visitors get is Signups::ConfirmationEmail.
#
# Only to a verified address, like the other emails about a team. Nothing a
# visitor typed is in it.
class SignupFormMailer < ApplicationMailer
  def full(form, user) = tell(form, user, "Your form \"#{form.name}\" is turning people away")

  def closed_for_bounces(form, user) = tell(form, user, "Your form \"#{form.name}\" is closed")

  def closed_for_complaints(form, user) = tell(form, user, "Your form \"#{form.name}\" is closed")

  def confirmation_back_on(form, user, reason)
    @reason = reason
    tell(form, user, "We turned the confirmation email of \"#{form.name}\" back on")
  end

  def closed_for_no_link_host(form, user) = tell(form, user, "Your form \"#{form.name}\" is closed")

  def not_sending(form, user, problems)
    @problems = problems
    tell(form, user, "Your form \"#{form.name}\" can't send its confirmation email")
  end

  def many_refusals(form, user) = tell(form, user, "People say they didn't sign up on \"#{form.name}\"")

  private

  def tell(form, user, subject)
    return unless user.email_verified?

    @form = form
    mail(to: user.email, subject: subject)
  end
end
