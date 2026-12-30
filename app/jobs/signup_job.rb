# Decides what a new sign-up gets, and sends its confirmation email. Everything
# that depends on the address is here and not in the web request, where a
# stranger could notice the difference.
class SignupJob < ApplicationJob
  queue_as :default

  GIVE_UP_AFTER = 1.day

  def perform(signup_id)
    signup = Signup.includes(signup_form: {team: :ses_configuration}).find_by(id: signup_id, state: "received")
    return if signup.nil?

    form = signup.signup_form
    return signup.block!("form_closed") unless form.open?
    return signup.block!("not_sent") if signup.created_at < GIVE_UP_AFTER.ago

    address = Signups::Address.new(signup.team, signup.email)
    if (reason = address.block_reason)
      return signup.block!(reason)
    end
    # Only the person can change what a team has about their address, and
    # without a confirmation email nobody knows who is asking.
    return signup.block!("already_known") unless form.confirmation_required? || address.new? || address.left?
    return signup.block!("no_mail") unless Signups::MailDomain.receives_mail?(signup.domain)
    return if add_at_once(signup)
    return unless claim(signup, address)

    result = Signups::ConfirmationSender.new(form).call(to: signup.email, url: signup.confirmation_url)
    record(signup, result)
  end

  private

  # On a form without a confirmation email. False when this one needs the email
  # after all: the check for bots wasn't passed, or too many were added already.
  # The row is locked and SQLite has one writer at a time, so the limits hold
  # however many come at once.
  def add_at_once(signup)
    added = Signup.transaction do
      signup.lock!
      # Read again: whoever turns this off, or the form, means now.
      form = SignupForm.find(signup.signup_form_id)
      next false if Signups::BotCheck.on? && signup.checked_at.nil?
      next false unless signup.received? && form.open? && form.adds_at_once?
      next false if added_too_often?(signup) || !Signups::Address.new(signup.team, signup.email).new?

      Signups::List.add(signup, state: "added")
      true
    end
    Signups::List.start_sequence(signup) if added
    added
  end

  # An address on many teams' lists at once, or many of one domain, is somebody
  # typing in other people's.
  def added_too_often?(signup)
    added = Signup.where(state: "added")
    mailbox = added.where(mailbox_digest: signup.mailbox_digest)
    most = Signup::MAIL_SERVICES.include?(signup.domain) ? Signup::ADDED_PER_MAIL_SERVICE_HOUR : Signup::ADDED_PER_DOMAIN_HOUR
    mailbox.exists?(team_id: signup.team_id) ||
      mailbox.where(created_at: 1.day.ago..).count >= Signup::ADDED_PER_DAY ||
      added.where(team_id: signup.team_id, domain_digest: signup.domain_digest, created_at: 1.hour.ago..).count >= most
  end

  # Before the email goes out, so two jobs can't both send one, and the limits
  # hold however many sign-ups come at once: SQLite has one writer at a time.
  def claim(signup, address)
    Signup.transaction do
      signup.lock!
      next false unless signup.received?

      # Read again: whoever turns forms off means now, also for a job that has started.
      unless SignupForm.published.joins(:team).exists?(id: signup.signup_form_id, teams: {signup_forms_enabled: true})
        signup.block!("form_closed")
        next false
      end
      if (reason = enough_emails(signup, address))
        signup.block!(reason)
        next false
      end
      signup.update!(state: "waiting", confirmation_sent_at: Time.current, next_try_at: nil)
    end
  end

  def enough_emails(signup, address)
    emails = Signup.where(mailbox_digest: signup.mailbox_digest).where.not(confirmation_sent_at: nil)
    today = emails.where(confirmation_sent_at: 1.day.ago..)
    here = today.where(team_id: signup.team_id)
    return "too_many_emails" if here.exists?(confirmation_sent_at: Signup::EMAIL_AGAIN_AFTER.ago..)
    return "too_many_emails" if here.count >= Signup::EMAILS_PER_TEAM_DAY || today.count >= Signup::EMAILS_PER_DAY

    suppressed_at = address.suppression&.suppressed_at
    "repeated_soft_bounce" if suppressed_at && emails.exists?(team_id: signup.team_id, confirmation_sent_at: suppressed_at..)
  end

  def record(signup, result)
    case result.outcome
    when :sent then signup.update!(ses_message_id: result.message_id)
    when :refused then signup.update!(state: "blocked", block_reason: "refused", confirmation_sent_at: nil)
    when :later
      signup.update!(state: "received", confirmation_sent_at: nil, next_try_at: result.wait.from_now)
      signup.signup_form.tell_admins_what_to_fix
    end
  end
end
