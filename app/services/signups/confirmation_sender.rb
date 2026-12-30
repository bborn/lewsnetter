module Signups
  # Hands one confirmation email to the team's own Amazon SES. It takes its turn
  # with everything else the AWS account sends (Ses::Pace), and doesn't look at
  # the team's send window or the gap between marketing emails: somebody is
  # waiting for it.
  class ConfirmationSender
    # `outcome`: :sent, :unknown (it may have gone out, so never again), :later
    # (nothing went out, `wait` says when to try again) or :refused.
    Result = Struct.new(:outcome, :message_id, :wait, :error)

    # The database can be busy, and Amazon's limits last a day.
    SOON = 1.minute
    LATER = 15.minutes
    MUCH_LATER = 1.hour
    LONGEST_TURN = 2

    def initialize(form)
      @form = form
      @team = form.team
    end

    def call(to:, url:, subject: nil)
      problem = CampaignSendCheck.team_problem(@team)
      problem ||= SignupForm::NO_SENDER if @form.sender_address.nil?
      problem ||= @form.web_address_problems.first
      return Result.new(:later, nil, MUCH_LATER, problem) if problem

      email = ConfirmationEmail.new(@form)
      message = {subject: subject || email.subject, html: email.html(url), text: email.text(url)}
      client, pretend = SesSender.resolve_client(@team)
      if pretend
        Rails.logger.info("[SES STUB] confirmation email for signup_form=#{@form.id}")
        return Result.new(:sent, "stub-#{SecureRandom.hex(8)}")
      end

      deliver(client, to, message)
    rescue EmailBlocks::Error => e
      Rails.logger.error("[Signups] couldn't build the confirmation email of signup_form=#{@form.id}: #{e.message}")
      Result.new(:later, nil, LATER, e.message)
    end

    # The same email to somebody on the team. Its button leads to a page that
    # says there's nothing there.
    def test(user)
      call(to: user.email, url: "https://#{@form.host}/confirm/test", subject: "[TEST] #{@form.confirmation_subject}")
    end

    private

    def deliver(client, to, message)
      pace = SesSender.note(@team) { Ses::Pace.for(@team) }
      return Result.new(:later, nil, SOON, "Other emails go first") if pace&.crowded?

      send = -> { hand_over(client, to, message, pace) }
      result = pace ? pace.unless_held(&send) : send.call
      result || Result.new(:later, nil, LATER, pace.hold_reason)
    end

    def hand_over(client, to, message, pace)
      configuration_set_name = SesSender.resolve_configuration_set_name(@team)
      SesSender.ensure_configuration_set(@team, configuration_set_name)
      SesSender.note(pace) { pace.wait_for_slot(longest: LONGEST_TURN) }
      sender = @form.sender_address
      request = {
        from_email_address: sender.formatted_from_address,
        destination: {to_addresses: [to]},
        content: {simple: {subject: {data: message[:subject]}, body: {html: {data: message[:html]}, text: {data: message[:text]}}}},
        # Without it, Amazon doesn't tell us about bounces and complaints.
        configuration_set_name: configuration_set_name
      }
      request[:reply_to_addresses] = sender.reply_to_addresses if sender.reply_to_addresses.any?
      response = client.send_email(**request)
      SesSender.note(pace) { pace.answered! }
      Result.new(:sent, response.message_id)
    rescue ActiveRecord::ActiveRecordError
      raise
    rescue => e
      error = Ses::SendError.new(e, from: sender.email)
      Rails.logger.warn("[Signups] signup_form=#{@form.id}: #{error.kind}: #{e.class}")
      tell_pace(pace, error)
      SesSender.forget_configuration_set_check(@team, e)
      case error.kind
      when :wait then Result.new(:later, nil, LATER, error.reason)
      when :stop then Result.new(:later, nil, MUCH_LATER, error.reason)
      when :refused then Result.new(:refused, nil, nil, e.message)
      else Result.new(:unknown, nil, nil, e.message)
      end
    end

    # As SesSender does.
    def tell_pace(pace, error)
      SesSender.note(pace) do
        pace.slow_down! if error.too_fast?
        if error.holds_account? then pace.hold!(error.reason, (error.kind == :wait) ? SesSender::HOLD : SesSender::LONG_HOLD)
        elsif error.kind == :unknown then pace.unanswered!(SesSender::NOT_ANSWERING)
        elsif error.service_error? then pace.answered!
        end
      end
    end
  end
end
