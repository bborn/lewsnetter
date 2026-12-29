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
      Signup.transaction do
        @signup.lock!
        next true if done?

        if (reason = Address.new(@signup.team, @signup.email).block_reason)
          @signup.block!(reason)
          next false
        end
        List.add(@signup, state: "confirmed", confirmed_at: Time.current, confirmed_ip: @ip)
        # Its own rules decide: once each, not for somebody in its exit segment, and so on.
        @signup.signup_form.welcome&.enroll!(@signup.subscriber)
        true
      end
    end

    # Pressing twice changes nothing, and neither does an older email's button.
    # Somebody who unsubscribed meanwhile stays unsubscribed.
    def done?
      @signup.confirmed? || @signup.added? ||
        @signup.signup_form.signups.where(email: @signup.email).where("confirmed_at > ?", @signup.created_at).exists?
    end
  end
end
