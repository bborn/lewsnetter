module Signups
  # The person pressed the button on the page their email led to. The link names
  # one sign-up, and all it can do is add that address to that form's list.
  class Confirmation
    def initialize(signup, ip:)
      @signup = signup
      @ip = ip
    end

    # True when they're on the list. False when the team may not email them.
    def call
      outcome = Signup.transaction do
        @signup.lock!
        next :done if done?

        if (reason = Address.new(@signup.team, @signup.email).block_reason)
          @signup.block!(reason)
          next :blocked
        end
        List.add(@signup, state: "confirmed", confirmed_at: Time.current, confirmed_ip: @ip)
        :added
      end
      List.start_sequence(@signup) if outcome == :added
      outcome != :blocked
    end

    # Pressing twice changes nothing, and neither does an older email's button.
    # Somebody who unsubscribed meanwhile stays unsubscribed.
    def done?
      @signup.confirmed? || @signup.added? ||
        @signup.signup_form.signups.where(email: @signup.email).where("confirmed_at > ?", @signup.created_at).exists?
    end
  end
end
