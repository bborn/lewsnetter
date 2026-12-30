# One try at a SignupForm, kept apart from the subscribers until the person
# confirms. It is also the record of what they agreed to, when and from where.
#
#   received   Saved by the web request. The job hasn't looked at it yet.
#   waiting    The confirmation email went out, or may have.
#   confirmed  They pressed the button, and `subscriber` is theirs.
#   added      Added at once, on a form without a confirmation email.
#              `checked_at` says that the check for bots was passed. It's
#              empty on an install that has none.
#   blocked    Nothing more will be sent. `block_reason` says why.
#
# The web request saves the same row for every address. Whatever depends on the
# address happens in SignupJob, so a stranger can't find out who is on a list.
class Signup < ApplicationRecord
  STATES = %w[received waiting confirmed added blocked].freeze
  UNCONFIRMED = %w[received waiting blocked].freeze

  # What the owner reads about a blocked one.
  BLOCK_REASONS = {
    "complaint" => "They marked an earlier email as spam",
    "hard_bounce" => "Their address bounced before",
    "repeated_soft_bounce" => "Their mailbox keeps bouncing, and one confirmation email has already been sent",
    "manual" => "The address is on your suppression list",
    "not_requested" => "They told us they didn't ask for your email",
    "gdpr_request" => "They asked to have their data erased",
    "no_mail" => "The address's domain can't receive email",
    "too_many_emails" => "The address was sent too many confirmation emails",
    "refused" => "Amazon SES refused the address",
    "not_sent" => "The confirmation email couldn't be sent for a day",
    "already_known" => "You already had this address, and without a confirmation email nobody knows who typed it",
    "form_closed" => "The form was closed before the confirmation email went out"
  }.freeze

  # Starting values. The first two can be raised for a team.
  PER_FORM_HOUR = 200
  PER_TEAM_DAY = 1000
  EMAIL_AGAIN_AFTER = 10.minutes
  EMAILS_PER_TEAM_DAY = 3
  EMAILS_PER_DAY = 10

  # Without a confirmation email. Past these, people get one after all.
  ADDED_PER_DAY = 3
  ADDED_PER_DOMAIN_HOUR = 20
  ADDED_PER_MAIL_SERVICE_HOUR = 100
  MAIL_SERVICES = %w[gmail.com googlemail.com outlook.com hotmail.com live.com msn.com yahoo.com ymail.com aol.com icloud.com me.com mac.com
    proton.me protonmail.com gmx.com gmx.net gmx.de web.de comcast.net].freeze

  LINK_WORKS_FOR = 7.days
  KEEP_UNCONFIRMED_FOR = 30.days
  # The job is asked again if it hasn't looked at the row by then.
  JOB_LOST_AFTER = 10.minutes

  MAX_TEXT = 100
  MOST_READ = 5000
  # Can't start with =, + or -: a spreadsheet would read it as a formula.
  EMAIL = /\A(?![=+-])[a-z0-9.!\#$%&'*+\/=?^_`{|}~-]{1,64}@(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]\z/
  # Anything a mail app could turn into a link. What a stranger types here can
  # end up in the owner's emails.
  LINK = %r{//|www\.|[\p{L}\d-]\.\p{L}{2,}}i
  UNSEEN = /[\p{C}\p{Zl}\p{Zp}]+/

  encrypts :email, deterministic: true, support_unencrypted_data: true
  normalizes :email, with: ->(email) { email.strip.downcase }

  belongs_to :team
  belongs_to :signup_form
  belongs_to :subscriber, optional: true

  scope :on_list, -> { where(state: %w[confirmed added]) }
  scope :due, ->(now = Time.current) { where(next_try_at: ..now) }

  generates_token_for :confirmation
  # The page that checks for bots.
  generates_token_for :check, expires_in: 1.hour

  before_validation do
    if email
      self.mailbox_digest = self.class.mailbox_digest(email)
      self.domain_digest = self.class.digest("signup-domain:#{domain}")
    end
  end

  validates :state, inclusion: {in: STATES}
  validates :block_reason, inclusion: {in: BLOCK_REASONS.keys}, allow_nil: true
  validate :email_must_be_an_address, on: :typed
  validate :answers_must_fit, on: :typed

  class << self
    # Spaces and characters nobody can see are taken out, not refused. What is
    # past MOST_READ isn't looked at: a huge text must cost no work, and what is
    # left is still too long for any answer.
    def tidy(text) = text.is_a?(String) ? text.first(MOST_READ).scrub("").gsub(UNSEEN, " ").squish : ""

    # The same, but a longer text keeps its lines.
    def tidy_lines(text)
      return "" unless text.is_a?(String)
      text.first(MOST_READ).scrub("").split(/\r?\n|\r/).map { tidy(it) }.join("\n").gsub(/\n{3,}/, "\n\n").strip
    end

    def text_mistake(text, max_length)
      if text.length > max_length
        "Keep this under #{max_length} characters."
      elsif text.match?(LINK)
        "Leave out web addresses."
      end
    end

    # One mailbox has many spellings: "sam+1@", and dots at Gmail. They share
    # the limits, or a stranger could fill somebody's inbox with them.
    def mailbox_digest(email)
      local, domain = email.to_s.strip.downcase.split("@", 2)
      local = local.to_s.sub(/(?<=.)\+.*\z/, "")
      if %w[gmail.com googlemail.com].include?(domain)
        local = local.delete(".")
        domain = "gmail.com"
      end
      digest("signup-mailbox:#{local}@#{domain}")
    end

    def digest(text) = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, text)
  end

  STATES.each { |name| define_method("#{name}?") { state == name } }

  def domain = email.to_s.split("@").last.to_s.strip.downcase

  def confirmation_token = generate_token_for(:confirmation)

  def confirmation_url = "https://#{signup_form.host}/confirm/#{confirmation_token}"

  def link_expired? = confirmation_sent_at.nil? || confirmation_sent_at < LINK_WORKS_FOR.ago

  def block!(reason)
    update!(state: "blocked", block_reason: reason, next_try_at: nil)
  end

  private

  def email_must_be_an_address
    return if email.to_s.length <= 254 && email.to_s.match?(EMAIL)
    errors.add(:email, email.blank? ? "Type your email address." : "That doesn't look like an email address.")
  end

  def answers_must_fit
    problem = "Type your first name." if first_name.nil? && signup_form.ask_first_name? && signup_form.first_name_required?
    problem ||= self.class.text_mistake(first_name.to_s, MAX_TEXT)
    errors.add(:first_name, problem) if problem
    signup_form.questions.each do |question|
      problem = question.mistake(fields[question.key])
      errors.add("fields.#{question.key}", problem) if problem
    end
  end
end
