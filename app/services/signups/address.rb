module Signups
  # What a team already knows about an address. Only SignupJob and the person's
  # own confirmation ask. The page a stranger sees never does.
  class Address
    def initialize(team, email)
      @team = team
      @email = email
    end

    # Every row: a CSV import and a sync can each have made one.
    def subscribers = @subscribers ||= @team.subscribers.with_email(@email).order(:id).to_a

    def suppression = @suppression ||= @team.suppressions.find_by(email: @email)

    # A Signup::BLOCK_REASONS key when nothing may be sent. Repeated soft
    # bounces aren't one: a mailbox that was full can work again.
    def block_reason
      # Also when the owner has taken the address off the suppression list.
      return "complaint" if suppression&.reason == "complaint" || subscribers.any?(&:complained_at)
      suppression.reason if suppression && !soft_bounces?
    end

    def soft_bounces? = suppression&.reason == "repeated_soft_bounce"

    # They unsubscribed, and nothing else is wrong with the address. Pressing the
    # button in a confirmation email proves it's them who wants to come back.
    def left? = subscribers.any? && suppression.nil? && subscribers.none? { it.subscribed || it.bounced_at || it.complained_at }

    def new? = subscribers.empty? && suppression.nil?
  end
end
