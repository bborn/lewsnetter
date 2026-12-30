require "ruby_llm/test_helper"

# The in-app agent with a scripted model: a key that looks real, and replies
# from `stub_replies`, so the conversation loop runs with no provider.
module ScriptedAgent
  include RubyLLM::TestHelper

  # What the model says in the same reply as a call, by the call's id.
  ALOUD = {}

  module ThinksAloud
    def complete(messages, **options, &)
      reply = super
      return reply unless (words = reply.tool_calls&.keys&.filter_map { |id| ALOUD[id] }&.first)
      yield RubyLLM::Chunk.new(role: :assistant, content: words, model_id: reply.model_id) if block_given?
      RubyLLM::Message.new(role: :assistant, content: words, model_id: reply.model_id, tool_calls: reply.tool_calls, input_tokens: 1, output_tokens: 1)
    end
  end
  RubyLLM::Provider.prepend(ThinksAloud)

  # A reply that some worker is busy with, for the length of the block.
  def working(chat)
    row = ChatReply.create!(chat: chat, user_id: chat.user_id, team_id: chat.team_id, message: chat.messages.last, run_token: "elsewhere", runs: 1, claimed_at: Time.current)
    yield row
  ensure
    row&.delete
  end

  def aloud(words, call) = call.tap { ALOUD[call.id] = words }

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
