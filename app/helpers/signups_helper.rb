# The owner's words on the public pages of a sign-up form. Always as text: HTML
# in them shows up as it was typed.
module SignupsHelper
  def signup_paragraphs(text)
    safe_join(text.split(/(?:\r?\n){2,}/).map { tag.p(signup_lines(it)) })
  end

  def signup_lines(text) = safe_join(text.split(/\r?\n/), tag.br)

  # The picture, or nil for the name.
  def signup_logo(form, preview: false)
    return unless (logo = Signups::Logo.for(form.team))

    tag.img src: preview ? logo.preview_path : "/f/#{form.slug}/logo?v=#{logo.version}", alt: form.brand_name, width: logo.width
  end

  # Who is behind the form, with their postal address.
  def signup_sender(form)
    [form.brand_name, PostalAddress.one_line(form.team.ses_configuration&.physical_postal_address)].compact_blank.join(" · ")
  end

  # The website of the app, for "Sent with".
  def app_home
    [ENV["MARKETING_BASE_URL"], ENV["BASE_URL"]].find { it.to_s.match?(%r{\Ahttps?://}) }
  end
end
