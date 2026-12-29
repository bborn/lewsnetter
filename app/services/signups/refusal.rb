module Signups
  # Somebody typed this person's address into a form, and they told us they
  # didn't ask for it. The team never emails the address again, unless its owner
  # takes it off the suppression list.
  class Refusal
    REASON = "not_requested"

    def initialize(signup)
      @signup = signup
      @address = Address.new(signup.team, signup.email)
    end

    def call
      Signup.transaction do
        @signup.lock!
        next if done?

        row = Suppression.suppress(team: @signup.team, email: @signup.email, reason: REASON, source: "signup_form:#{@signup.signup_form_id}")
        # That one alone doesn't stop a form's email.
        row.update!(reason: REASON) if row.reason == "repeated_soft_bounce"
        # Taking the address off the list later must not bring the emails back.
        @address.subscribers.select(&:subscribed).each { it.update!(subscribed: false, unsubscribed_at: Time.current) }
        if @signup.confirmed? || @signup.added?
          @signup.update!(block_reason: REASON)
        else
          @signup.block!(REASON)
        end
      end
      @signup.signup_form.tell_admins_about_refusals
    end

    def done? = Address.new(@signup.team, @signup.email).suppression.then { it.present? && it.reason != "repeated_soft_bounce" } && @address.subscribers.none?(&:subscribed)
  end
end
