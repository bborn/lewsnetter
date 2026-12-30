# frozen_string_literal: true

module AI
  # Whether a team can use the AI, whose key pays for it, and whether there is a
  # limit. Everything that calls the model, or offers to, asks here.
  #
  # A team that saved its own key (AI::Key) uses that one, with no limit, and
  # nothing is counted. When that key fails the request fails: it is never tried
  # on the app's. Every other team uses the key the app is set up with, and the
  # limit is whatever whoever runs the app has set, usually none.
  #
  # Keep one of these for a whole request. The key can be saved or removed while
  # it runs.
  class Access
    # The AI failed, for a reason the person should read.
    class Failed < StandardError; end

    attr_reader :team

    def initialize(team, config: Llm::Configuration.current)
      @team = team
      @config = config
      @own_key = team&.ai_key
    end

    # :team for its own, :app for the one the app is set up with, or nil when
    # there is no key and the AI is off.
    def key
      return :team if @own_key

      :app if app_key?
    end

    def usable? = key.present?

    def limited? = key == :app && allowance.limited?

    def allowance = @allowance ||= Allowance.new(team, config: @config)

    # Why a new request may not start, in words for the person. Nil when it may.
    def refusal
      return @own_key.unreadable if @own_key

      allowance.refusal if limited?
    end

    # What the page says about what is left. Nil when there is nothing to say.
    def notice = (allowance.notice if limited?)

    # Whether the running request should stop (Allowance#overrun?).
    def overrun? = limited? && allowance.overrun?

    # Whether there is AI for the team without a key of its own.
    def app_key? = @config.usable?

    # Whether the team has a page for its own key. Without a limit a key of its
    # own gains it nothing, so an install that sets none never shows it.
    def own_key_page? = @own_key.present? || allowance.limited?

    # Settings for the team's own key, or nil for the app's. A saved chat takes
    # them with `chat.with_context` at the start of every turn.
    def context = (@context ||= @own_key.context if @own_key)

    def default_model
      # The app can be set up with a model Anthropic doesn't have.
      return Llm::Configuration::DEFAULT_MODEL if @own_key && !@config.anthropic_model?

      @config.default_model
    end

    # The model a saved chat has to change to, because the one it has is another
    # provider's than the key it goes on with. Nil when it can keep it.
    def model_for(chat)
      claude = chat.provider.to_s == "anthropic"
      return (default_model unless claude) if @own_key

      default_model if claude && !@config.anthropic_model? && chat.model_id != default_model
    end

    # A new chat with the model, on the right key.
    def chat(model: default_model)
      @own_key ? context.chat(model: model, provider: :anthropic) : RubyLLM.chat(model: model)
    end

    # Runs one request, however many calls it takes, and yields the AI::Request
    # (Allowance#spend).
    def spend(name, **options, &block)
      return allowance.spend(name, **options, &block) unless @own_key

      on_own_key(name, **options, &block)
    end

    # What went wrong with the team's own key, in words for the person. Nil when
    # the request ran on the app's, or failed for another reason.
    def explain(error) = @own_key&.explain(error)

    private

    # The cost is saved without the team. With it, Allowance#settle would charge
    # the team for these calls once the key is removed. Nor is this ever
    # Request.current, which a call on the app's key would join uncounted.
    def on_own_key(name, id: SecureRandom.uuid)
      request = Request.new(id: id, team: team)
      result = RubyLLM.with_owner(nil) { RubyLLM.workflow(name, id: id) { yield request } }
      @own_key.worked
      result
    rescue RubyLLM::Error => error
      @own_key.failed(error)
      raise
    end
  end
end
