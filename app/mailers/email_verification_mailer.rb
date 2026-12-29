# Sends the link that proves a user can read mail at their address. Goes out
# through the system mailer (credentials system_mail), like Devise's
# password resets. See User#email_verification_token.
class EmailVerificationMailer < ApplicationMailer
  def verify(user)
    @user = user
    @verification_url = verify_email_url(token: user.email_verification_token)
    @expires_in_words = ActiveSupport::Duration.build(User::EMAIL_VERIFICATION_EXPIRES_IN.to_i).inspect
    mail(to: @user.email, subject: "Verify your email for #{I18n.t("application.name")}")
  end
end
