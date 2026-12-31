# Every string that names the app, kept together because YAML can't read a
# setting. The rest of each section is in its own .en.yml file.
name = Brand.name
name_html = ERB::Util.html_escape(name)

signature = {
  html: <<~HTML
    <p>If you have any questions, please don't hesitate to <a href="mailto:%{support_email}">send us an email</a>.</p>
    <p>Thanks,<br>The #{name_html} Team</p>
  HTML
}

email_sending = {
  show: {
    description: "Bring your own AWS SES account. #{name} sends every campaign for %{team_name} through these credentials, so your team's sending reputation stays in your hands."
  }
}

{
  en: {
    application: {name: name},
    email_sending: email_sending,
    account: {email_sending: email_sending},
    user_mailer: {
      signature: signature,
      invited: {
        subject: "Invitation to join %{team_name} on #{name}!",
        body: {
          html: <<~HTML
            <p>
              %{inviter_name} has invited you to join %{team_name} on #{name_html}.
              You can join %{team_name} by clicking the button below.
            </p>
          HTML
        },
        signature: signature
      },
      welcome: {
        subject: "Welcome to #{name}!",
        heading: "Welcome to #{name}!",
        signature: signature
      }
    }
  }
}
