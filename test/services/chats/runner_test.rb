# frozen_string_literal: true

require "test_helper"
require "support/ai_limits"
require "support/anthropic_wire"
require "support/swaps_methods"

# What a run asks the provider for, and with whose key, when a reply takes more
# than one of them.
class Chats::RunnerTest < ActiveSupport::TestCase
  include ScriptedAgent
  include AILimits
  include AnthropicWire
  include SwapsMethods

  setup do
    @app_key = RubyLLM.config.anthropic_api_key
    RubyLLM.config.anthropic_api_key = "test-key"
    @user = create(:onboarded_user)
    @team = @user.current_team
    @reader = create(:subscriber, team: @team, external_id: "ada")
    @chat = @team.chats.create!(user: @user, model: @model)
    @reply = ChatReply.take(@chat, message: @chat.messages.create!(role: "user", content: "Note two things"))
  end

  teardown { RubyLLM.config.anthropic_api_key = @app_key }

  def track(name) = {type: "tool_use", id: "toolu_#{name}", name: "events_track", input: {external_subscriber_id: "ada", name: name}}

  def run_once(**options) = Chats::Runner.new(ChatReply.find(@reply.id), **options).call

  # Answers with two calls, and is over once the first has changed something.
  def cut_after_the_first(&cut)
    anthropic { says("I'll note both.", track("one"), track("two")) }
    run_once(stopping: -> { @reader.events.any?.tap { |changed| cut&.call if changed } && cut.nil? })
  end

  def noted = @reader.events.order(:id).pluck(:name)

  def results = @chat.messages.where(role: "tool").order(:id).pluck(:content)

  test "handed over between two calls of one reply: each runs once" do
    assert_equal :handed_over, cut_after_the_first
    assert_equal ["one"], noted

    anthropic { says("Noted both.") }
    assert_equal :over, run_once
    assert_equal %w[one two], noted
    assert_equal 2, results.size
    assert_equal 2, on_wire.size
    asked = on_wire.last.body["messages"].to_s
    assert_includes asked, "toolu_one"
    assert_includes asked, "toolu_two"
    assert_empty ChatReply.all
  end

  test "stopped between two calls of one reply: the second doesn't run, then or later" do
    cut_after_the_first { ChatReply.update_all(stopped: true) }
    assert_equal ["one"], noted
    assert_empty ChatReply.all

    anthropic { says("Hello.") }
    @reply = ChatReply.take(@chat, message: @chat.messages.create!(role: "user", content: "Hi"))
    run_once
    assert_equal ["one"], noted
    assert_equal "Hello.", @chat.messages.where(role: "assistant").order(:id).last.content
  end

  test "stopped before the next request: it isn't sent" do
    anthropic { says(nil, track("one")) }
    run_once(stopping: -> { ChatReply.update_all(stopped: true) if noted.any? })
    assert_equal 1, on_wire.size
  end

  test "Stop while the provider doesn't answer: it isn't asked again" do
    chat = @chat
    anthropic do
      # ruby_llm looks once a second.
      sleep 1.1
      ChatReply.update_all(stopped: true)
      Chat.where(id: chat.id, claimed_until: Time.current..).update_all(cancelled: true)
      refuses(529, "overloaded_error", "Overloaded")
    end
    assert_equal :over, run_once
    assert_equal 1, on_wire.size
    assert_empty ChatReply.all
    assert_empty @chat.messages.where(role: "assistant").pluck(:content).compact_blank
    assert_not Chat.find(@chat.id).cancelled
  end

  test "a page that can't be told what a tool did doesn't lose it" do
    anthropic { |sent| sent.body["messages"].to_s.include?("tool_result") ? says("Noted.") : says(nil, track("one")) }
    original = ChatChannel.method(:broadcast_to)
    swapping(ChatChannel, :broadcast_to, ->(key, payload) { (payload[:type] == "tool_result") ? raise(ActiveRecord::StatementTimeout) : original.call(key, payload) }) { run_once }
    assert_equal ["one"], noted
    assert_equal 1, results.size
    assert_equal "Noted.", @chat.messages.where(role: "assistant").order(:id).last.content
  end

  test "a key saved while the reply waits for its next run is the one that run uses" do
    limits per_team: "2"
    cut_after_the_first
    assert_equal ["test-key"], on_wire.map(&:key)
    key = own_key(@team)
    anthropic { says("Noted both.") }
    run_once
    assert_equal ["test-key", key], on_wire.map(&:key)
  end

  test "a key removed while the reply waits for its next run: ours only within the limit" do
    limits per_team: "0"
    key = own_key(@team)
    cut_after_the_first
    AI::Key.where(team: @team).delete_all
    anthropic { says("Noted both.") }
    run_once
    assert_equal [key], on_wire.map(&:key)
    assert_equal %w[one two], noted, "the calls it made already need no AI"
    assert_empty ChatReply.all
  end

  test "what each run asked for is charged once" do
    limits per_team: "2"
    cut_after_the_first
    anthropic { says("Noted both.") }
    run_once
    usages = RubyLLM::ActiveRecord::Usage.where(chat: @chat)
    assert_equal 2, usages.count
    assert_equal usages.ids.sort, @team.ai_spends.pluck(:usage_id).sort
  end
end
