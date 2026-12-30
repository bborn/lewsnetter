# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"
require "support/ai_limits"
require "support/anthropic_wire"

# The agent on a team's own key: streaming, the calls that follow a tool, an
# approval, and keys that come and go while a chat is open.
class OwnAIKeyChannelTest < ActionCable::Channel::TestCase
  include BlockEmailTools
  include AILimits
  include AnthropicWire

  tests ChatChannel

  setup do
    @current = Llm::Configuration.singleton_class.instance_method(:current)
    @app_key = RubyLLM.config.anthropic_api_key
    limits per_team: "2"
    RubyLLM.config.anthropic_api_key = "test-key"
    @campaign = draft
    @chat = @team.chats.create!(user: @user)
    stub_connection current_user: @user
    subscribe(chat_id: @chat.id)
  end

  teardown do
    Llm::Configuration.singleton_class.define_method(:current, @current)
    RubyLLM.config.anthropic_api_key = @app_key
  end

  def events = broadcasts(ChatChannel.broadcasting_for(ChatChannel.stream_key(@chat))).map { |payload| JSON.parse(payload) }

  def said = @chat.messages.where(role: "assistant").order(:id).pluck(:content)

  test "a streamed answer, a tool call and the call after it all use the team's key" do
    key = own_key(@team)
    answers = [calls(:segments_list), says("You have none.")]
    anthropic { answers.shift }
    perform :send_message, content: "Which segments do I have?"

    assert_equal [[key, "api.anthropic.com", true]] * 2, on_wire.map { |r| [r.key, r.host, r.body["stream"]] }
    assert_includes on_wire.last.body["messages"].to_s, "tool_result"
    assert_equal "You have none.", events.select { |e| e["type"] == "chunk" }.map { |e| e["content_delta"] }.join
    assert_equal "You have none.", said.last
    assert_empty @team.ai_spends
    assert_equal [nil], RubyLLM::ActiveRecord::Usage.where(chat: @chat).map(&:owner).uniq
  end

  test "a tool that asks the model itself uses the team's key too" do
    key = own_key(@team)
    draft = {subject_candidates: [{subject: "Hi", rationale: "r"}], preheader: "p", markdown_body: "Body", suggested_send_time: "Tuesday"}.to_json
    answers = [calls(:llm_draft_campaign, brief: "Say hi"), says(draft), says("Here is a draft.")]
    anthropic { answers.shift }
    perform :send_message, content: "Draft something"

    assert_equal [key] * 3, on_wire.map(&:key)
    assert_equal "Here is a draft.", said.last
    assert_empty @team.ai_spends
  end

  test "going on after an approval uses the team's key" do
    key = own_key(@team)
    segment = create(:segment, team: @team)
    answers = [calls(:segments_delete, id: segment.id), says("Gone.")]
    anthropic { answers.shift }
    perform :send_message, content: "Delete it"
    question = @chat.reload.pending_questions.first
    perform :approve, tool_call_id: question.id

    refute Segment.exists?(segment.id)
    assert_equal [key] * 2, on_wire.map(&:key)
  end

  test "a chat that stays open follows the key: ours, the team's, another, ours again" do
    perform :send_message, content: "1"
    first = own_key(@team)
    perform :send_message, content: "2"
    second = own_key(@team, "sk-ant-api03-second-key-12345")
    perform :send_message, content: "3"
    AI::Key.find_by(team: @team).destroy!
    perform :send_message, content: "4"

    assert_equal ["test-key", first, second, "test-key"], on_wire.map(&:key)
    assert_equal 2, @team.ai_spends.count
  end

  test "past the limit a key of its own lets the team go on" do
    used 2
    perform :send_message, content: "Hello"
    assert_empty on_wire
    key = own_key(@team)
    perform :send_message, content: "Hello"
    assert_equal [key], on_wire.map(&:key)
    assert_equal ["Fine."], said
  end

  test "an app with no key of its own runs the chat on the team's" do
    limits per_team: "0"
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: {"AI_MONTHLY_LIMIT_PER_TEAM" => "0"}) }
    RubyLLM.config.anthropic_api_key = nil
    key = own_key(@team)
    segment = create(:segment, team: @team)
    answers = [calls(:segments_delete, id: segment.id), says("Gone.")]
    anthropic { answers.shift }
    perform :send_message, content: "Delete it"
    perform :approve, tool_call_id: @chat.reload.pending_questions.first.id
    assert_equal [key] * 2, on_wire.map(&:key)
    assert_equal "Gone.", said.last
  end

  test "an app with no key of its own carries on after the page is reloaded" do
    limits per_team: "0"
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: {"AI_MONTHLY_LIMIT_PER_TEAM" => "0"}) }
    RubyLLM.config.anthropic_api_key = nil
    key = own_key(@team)
    segment = create(:segment, team: @team)
    %i[approve decline].zip([false, true], ["Gone.", "Kept."]).each do |answer, there, reply|
      answers = [calls(:segments_delete, id: segment.id), says(reply)]
      anthropic { answers.shift }
      perform :send_message, content: "Delete it"
      subscribe(chat_id: @chat.id)
      perform answer, tool_call_id: @chat.reload.pending_questions.first.id
      assert_equal there, Segment.exists?(segment.id)
      assert_equal reply, said.last
      segment = create(:segment, team: @team)
    end
    assert_equal [key] * 4, on_wire.map(&:key)
  end

  test "a chat with another provider's model goes on with Claude, and back when the key is removed" do
    # Other tests can leave a list of models with only one in it.
    models = RubyLLM.models
    RubyLLM::Models.instance_variable_set(:@instance, RubyLLM::Models.new(RubyLLM::Models.models_from_bundle))
    openai = RubyLLM.config.openai_api_key
    RubyLLM.config.openai_api_key = "test-openai"
    env = {"ANTHROPIC_API_KEY" => "x", "LLM_PROVIDER" => "openai_compatible", "LLM_DEFAULT_MODEL" => "gpt-4o", "AI_MONTHLY_LIMIT_PER_TEAM" => "2"}
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: env) }
    @chat = @team.chats.create!(user: @user, model: "gpt-4o", provider: "openai")
    key = own_key(@team)
    segment = create(:segment, team: @team)
    subscribe(chat_id: @chat.id)
    answers = [says("Hello."), calls(:segments_delete, id: segment.id), says("Gone.")]
    anthropic { answers.shift }
    perform :send_message, content: "Hello"
    perform :send_message, content: "Delete it"
    perform :approve, tool_call_id: @chat.reload.pending_questions.first.id

    assert_equal [[key, Llm::Configuration::DEFAULT_MODEL]] * 3, on_wire.map { |r| [r.key, r.body["model"]] }
    assert_equal ["Hello.", "Gone."], said.compact_blank
    refute Segment.exists?(segment.id)

    AI::Key.where(team: @team).delete_all
    perform :send_message, content: "Hello"
    assert_equal ["api.openai.com", "gpt-4o"], [on_wire.last.host, on_wire.last.body["model"]]

    # Changing the model in an open chat keeps the page up to date and the steps
    # counted.
    own_key(@team)
    answers = [calls(:segments_list), says("None.")]
    shown = events.size
    perform :send_message, content: "Which segments do I have?"
    assert_equal %w[tool_call tool_result message_end], events.drop(shown).pluck("type") & %w[tool_call tool_result message_end]
  ensure
    RubyLLM.config.openai_api_key = openai
    RubyLLM::Models.instance_variable_set(:@instance, models)
  end

  test "a key that can't be read: the message goes back in the box" do
    own_key(@team)
    AI::Key.connection.execute("UPDATE ai_keys SET api_key = '{\"p\":\"AAAA\",\"h\":{\"iv\":\"AAAAAAAAAAAAAAAA\",\"at\":\"AAAAAAAAAAAAAAAAAAAAAA==\"}}'")
    perform :send_message, content: "Hello"
    assert_match "can't be read", transmissions.first["message"]
    assert_equal "Hello", transmissions.first["content"]
    assert_empty on_wire
  end

  test "an approval waits for a key that can be read" do
    key = own_key(@team)
    segment = create(:segment, team: @team)
    answers = [calls(:segments_delete, id: segment.id), says("Gone.")]
    anthropic { answers.shift }
    perform :send_message, content: "Delete it"
    question = @chat.reload.pending_questions.first
    AI::Key.connection.execute("UPDATE ai_keys SET api_key = '{\"p\":\"AAAA\",\"h\":{\"iv\":\"AAAAAAAAAAAAAAAA\",\"at\":\"AAAAAAAAAAAAAAAAAAAAAA==\"}}'")
    perform :approve, tool_call_id: question.id
    assert Segment.exists?(segment.id)
    assert_match "can't be read", transmissions.first["message"]
    assert_equal "approval_request", transmissions.second["type"]

    own_key(@team)
    perform :approve, tool_call_id: question.id
    refute Segment.exists?(segment.id)
    assert_equal [key] * 2, on_wire.map(&:key)
  end

  # The team is past its limit, begins on its own key, and takes the key away
  # while a call waits for approval.
  test "a turn that began on the team's key can't finish past the limit on ours" do
    used 2
    key = own_key(@team)
    segment = create(:segment, team: @team)
    answers = [calls(:segments_delete, id: segment.id), says("Gone.")]
    anthropic { answers.shift }
    perform :send_message, content: "Delete it"
    AI::Key.where(team: @team).delete_all

    perform :approve, tool_call_id: @chat.reload.pending_questions.first.id
    refute Segment.exists?(segment.id), "They said yes, so it runs"
    assert_equal [key], on_wire.map(&:key)
  end

  test "a turn on the team's key isn't stopped by the limit" do
    limits per_team: "0"
    used 5
    key = own_key(@team)
    answers = [calls(:segments_list), calls(:segments_list), says("None.")]
    anthropic { answers.shift }
    perform :send_message, content: "Which segments do I have?"
    assert_equal [key] * 3, on_wire.map(&:key)
    assert_equal "None.", said.last
  end

  test "a tool that asks the model after the key is gone is counted" do
    key = own_key(@team)
    draft = {subject_candidates: [{subject: "Hi", rationale: "r"}], preheader: "p", markdown_body: "Body", suggested_send_time: "Tuesday"}.to_json
    answers = [calls(:llm_draft_campaign, brief: "Say hi"), says(draft), says("Here is a draft.")]
    anthropic do
      AI::Key.where(team: @team).delete_all
      answers.shift
    end
    perform :send_message, content: "Draft something"
    assert_equal [key, "test-key", key], on_wire.map(&:key)
    assert_equal 1, @team.ai_spends.count
  end

  test "a refused key is said in plain words, and nothing goes to ours" do
    key = own_key(@team)
    anthropic { |request| refuses(401, "authentication_error", "invalid x-api-key #{request.key}") }
    perform :send_message, content: "Hello"

    assert_equal [key], on_wire.map(&:key)
    assert_equal "Anthropic doesn't accept your team's key. A team admin can fix this on the AI page.", said.last
    assert_equal "refused", AI::Key.find_by(team: @team).problem
    assert_not_includes [events, transmissions, @chat.messages.map(&:attributes)].to_s, key
  end

  test "a key that stops working halfway through a turn doesn't finish it on ours" do
    key = own_key(@team)
    answers = [calls(:segments_list), refuses(400, "invalid_request_error", "Your credit balance is too low")]
    anthropic { answers.shift }
    perform :send_message, content: "Which segments do I have?"
    assert_equal [key] * 2, on_wire.map(&:key)
    assert_match "out of credit", said.last
  end

  test "a key removed while a turn runs: the turn ends on it, the next one is ours" do
    key = own_key(@team)
    answers = [calls(:segments_list), says("None."), says("Hello.")]
    anthropic do
      AI::Key.where(team: @team).delete_all
      answers.shift
    end
    perform :send_message, content: "Which segments do I have?"
    perform :send_message, content: "Hello"
    assert_equal [key, key, "test-key"], on_wire.map(&:key)
    assert_equal 1, @team.ai_spends.count
  end

  # Runs the block with the key removed right after it was read for the nth time:
  # first where the message is taken, then in the job.
  def key_goes_after(reads)
    original = AI::Key.instance_method(:context)
    AI::Key.define_method(:context) { |&more| original.bind_call(self, &more).tap { AI::Key.where(id: id).delete_all if (reads -= 1).zero? } }
    yield
  ensure
    AI::Key.define_method(:context, original)
  end

  test "a key removed between the job's check and its call: the whole run is still the team's" do
    key = own_key(@team)
    key_goes_after(2) { perform :send_message, content: "Hello" }
    assert_equal [key], on_wire.map(&:key)
    assert_equal [nil], RubyLLM::ActiveRecord::Usage.where(chat: @chat).map(&:owner)
  end

  test "a key removed while the reply waits for a worker: it runs on ours, within the limit" do
    own_key(@team)
    key_goes_after(1) { perform :send_message, content: "Hello" }
    assert_equal ["test-key"], on_wire.map(&:key)
    assert_equal 1, @team.ai_spends.count

    limits per_team: "0"
    own_key(@team)
    key_goes_after(1) { perform :send_message, content: "And again" }
    assert_equal 1, on_wire.size, "nothing is asked without room under the limit"
    assert_equal AI::Access.new(@team).refusal, said.last
  end

  test "the agent, the API and the admin pages don't know about the key" do
    files = Rails.root.glob("app/{mcp,avo,controllers/api,views/api,controllers/webhooks}/**/*").select(&:file?)
    assert_operator files.size, :>, 50
    assert_empty files.select { |file| file.read.match?(/ai_keys?\b|AI::Key\b|AIKey/) }
    refute AI::Key.include?(Webhooks::Outgoing::IssuingModel)
    refute AI::Key.new.respond_to?(:api_attributes)
  end
end
