require "support/scripted_agent"

# Limits on the AI, and calls that use it up. Goes with ScriptedAgent, which
# gives the app a key.
module AILimits
  def limits(per_team: nil, all_teams: nil, notes_to: nil)
    env = {"ANTHROPIC_API_KEY" => "test-key", "AI_MONTHLY_LIMIT_PER_TEAM" => per_team, "AI_MONTHLY_LIMIT_ALL_TEAMS" => all_teams, "AI_LIMIT_NOTES_TO" => notes_to}.compact
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: env) }
  end

  # A call to the model, as RubyLLM records it.
  def used(dollars, team: @team, at: Time.current, workflow_id: SecureRandom.uuid, **more)
    RubyLLM::ActiveRecord::Usage.create!(operation: "chat", provider: "anthropic", model: "claude-sonnet-4-6", status: "succeeded",
      total_cost: dollars, owner: team, workflow_id: workflow_id, created_at: at, **more)
  end

  def access(team = @team) = AI::Access.new(Team.find_by!(id: team.id))

  # The registry in tests has no prices. The one RubyLLM ships does: $3 and $15 per million.
  def with_prices
    priced = RubyLLM::Models.models_from_bundle.find { |model| model.id == "claude-sonnet-4-6" && model.provider == "anthropic" }
    registry = Object.new.tap { |r| r.define_singleton_method(:find) { |*| priced } }
    original = RubyLLM.method(:models)
    RubyLLM.define_singleton_method(:models) { registry }
    yield
  ensure
    RubyLLM.define_singleton_method(:models, original)
  end
end
