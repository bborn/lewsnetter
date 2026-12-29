require "ruby_llm/test_helper"

# The in-app agent with a scripted model: a key that looks real, and replies
# from `stub_replies`, so the conversation loop runs with no provider.
module ScriptedAgent
  include RubyLLM::TestHelper

  def self.included(base)
    base.setup do
      @original_llm = Llm::Configuration.singleton_class.instance_method(:current)
      Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: {"ANTHROPIC_API_KEY" => "test-key"}) }
      # A registry row keeps acts_as_chat from resolving a model, which needs a key.
      @model = RubyLLM::ActiveRecord::Model.find_or_create_by!(model_id: "claude-sonnet-4-6", provider: "anthropic") { |m| m.name = "Claude Sonnet 4.6" }
    end
    base.teardown { Llm::Configuration.singleton_class.define_method(:current, @original_llm) }
  end
end
