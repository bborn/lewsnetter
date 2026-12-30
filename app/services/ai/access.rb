# frozen_string_literal: true

module AI
  # Whether a team can use the AI, whose key pays for it, and whether there is a
  # limit. Everything that calls the model, or offers to, asks here. Today
  # everyone uses the key the app is set up with, and the limit is whatever
  # whoever runs the app has set, usually none.
  class Access
    attr_reader :team

    def initialize(team, config: Llm::Configuration.current)
      @team = team
      @config = config
    end

    # :app, or nil when there is no key and the AI is off.
    def key = (:app if @config.usable?)

    def usable? = key.present?

    def limited? = usable? && allowance.limited?

    def allowance = @allowance ||= Allowance.new(team, config: @config)

    # Why a new request may not start, in words for the person. Nil when it may.
    def refusal = (allowance.refusal if limited?)

    # What the page says about what is left. Nil when there is nothing to say.
    def notice = (allowance.notice if limited?)

    # Whether the running request should stop (Allowance#overrun?).
    def overrun? = limited? && allowance.overrun?

    # Runs one request (Allowance#spend).
    def spend(...) = allowance.spend(...)
  end
end
