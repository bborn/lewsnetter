require "support/fake_ses"

# A team with a published sign-up form, on an Amazon SES that answers what the
# test says. `@emails` holds every email Amazon was asked to send. No test asks
# the real DNS.
module SignupForms
  extend ActiveSupport::Concern
  include FakeSes

  included do
    setup do
      Rails.cache.clear
      sign_out @user unless is_a?(ActionDispatch::SystemTestCase)
      @original_mail_domain = Signups::MailDomain.method(:receives_mail?)
      Signups::MailDomain.define_singleton_method(:receives_mail?) { |domain| domain != "nomail.example" }
      @team.update!(name: "Harbor Books", signup_forms_enabled: true)
      @team.ses_configuration.update!(physical_postal_address: "1 Pier Road, Duluth, MN 55802", sandbox: false)
      @form = signup_form
      @form.publish!
      @emails = []
      ses
    end

    teardown { Signups::MailDomain.define_singleton_method(:receives_mail?, @original_mail_domain) }
  end

  def signup_form(**attributes)
    @team.signup_forms.create!(name: "Sunday notes", headline: "One good email every Sunday.", sender_address: @sender,
      tags: ["from-form"], **attributes)
  end

  def ses(&answer)
    super
    emails = @emails
    inner = Aws.config[:sesv2][:stub_responses][:send_email]
    Aws.config[:sesv2] = {stub_responses: {send_email: ->(context) do
      emails << context.params
      inner.call(context)
    end}}
  end

  def path(form = @form) = "/f/#{form.slug}"

  # Opens the page, waits like a person, and sends it. The tries of a visitor
  # are limited, so each one comes from a visitor of its own unless told.
  def sign_up(email, form: @form, ip: nil, headers: {}, **typed)
    @visitor = @visitor.to_i + 1
    headers = {"REMOTE_ADDR" => ip || "203.0.113.#{@visitor}"}.merge(headers)
    get path(form), headers: headers
    stamp = css_select("input[name=stamp]").first&.[]("value")
    travel 5.seconds
    post path(form), params: {stamp: stamp, notes_2: "", email: email, **typed}, headers: headers
  end

  def confirm(signup, headers: {})
    post "/confirm/#{signup.confirmation_token}", headers: headers
  end

  def last_signup = Signup.order(:id).last

  def html_of(email) = email.dig(:content, :simple, :body, :html, :data)

  def text_of(email) = email.dig(:content, :simple, :body, :text, :data)
end
