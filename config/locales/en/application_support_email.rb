# The From address for system mail (Devise, ApplicationMailer, Bullet Train
# mailers), read as I18n.t("application.support_email"). It lives here rather
# than in application.en.yml so each install sets its own: SUPPORT_EMAIL
# wins, then credentials system_mail.from (see AGENTS.md), then a placeholder.
# In production it must be an address your system SES account can send from.
{
  en: {
    application: {
      support_email: ENV["SUPPORT_EMAIL"].presence ||
        Rails.application.credentials.dig(:system_mail, :from).presence ||
        "system@example.com"
    }
  }
}
