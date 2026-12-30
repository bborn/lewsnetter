# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"
require "support/ai_limits"

# The agent, for a team with a limit and for an app with none.
class AILimitChannelTest < ActionCable::Channel::TestCase
  include BlockEmailTools
  include ScriptedAgent
  include AILimits

  tests ChatChannel

  setup do
    @campaign = draft
    @chat = @campaign.chats.create!(team: @team, user: @user, model: @model)
    stub_connection current_user: @user
  end

  def events(chat = @chat) = broadcasts(ChatChannel.broadcasting_for(ChatChannel.stream_key(chat))).map { |payload| JSON.parse(payload) }

  test "somebody's own copy with their own key: never counted, never shown, never stopped" do
    main = @team.chats.create!(user: @user, model: @model)
    used 1000
    [@chat, main].each do |chat|
      subscribe(chat_id: chat.id)
      stub_replies "Here you go.", "And again."
      perform :send_message, content: "Hello"
      perform :send_message, content: "More"
      assert_equal %w[user assistant] * 2, chat.messages.where(role: %w[user assistant]).order(:id).pluck(:role)
      assert_empty transmissions
      assert_empty events(chat).select { |e| e.key?("allowance") || e["type"] == "allowance" }
    end
    assert_empty AI::Spend.all
    assert_equal({ready: true}, EmailBlocks::EditorPage.new(@campaign, routes: Rails.application.routes.url_helpers).as_json[:agent])
  end

  test "a turn is charged to the team, and the panel hears what is left" do
    limits per_team: "2"
    used 1.7
    subscribe(chat_id: @chat.id)
    stub_replies "Done."
    perform :send_message, content: "Hello"

    usage = RubyLLM::ActiveRecord::Usage.order(:id).last
    assert_equal [@team, @chat], [usage.owner, usage.chat]
    assert_equal 2, @team.ai_spends.count
    assert_equal "chat-#{@chat.id}-#{events.last["turn"]}", @team.ai_spends.order(:id).last.request
    assert_equal ["turn_end", "low"], [events.last["type"], events.last.dig("allowance", "state")]
  end

  test "at the limit a message isn't taken, and goes back in the box" do
    limits per_team: "2"
    used 2
    subscribe(chat_id: @chat.id)
    perform :send_message, content: "Hello"
    assert_empty @chat.messages
    error, allowance = transmissions
    back = Time.current.utc.next_month.strftime("%B 1")
    assert_equal ["error", "Your team has used this month's AI. It's back on #{back}.", "Hello"], error.values_at("type", "message", "content")
    assert_equal ["allowance", "out"], [allowance["type"], allowance.dig("allowance", "state")]

    AI::Allowance.new(@team).add(1, reference: "stripe:pi_1")
    stub_replies "Hi."
    perform :send_message, content: "Hello"
    assert_equal ["Hello"], @chat.messages.where(role: "user").pluck(:content).map { |c| EmailBlocks::EditorChat.spoken(c) }
  end

  # The scripted model says the reply was 1 token long, as a stream that breaks
  # off does.
  test "a reply that asks for a tool counts for the text that arrived" do
    limits per_team: "2"
    subscribe(chat_id: @chat.id)
    stub_replies aloud("a" * 40_000, tool_call(:brand_get)), "Done."
    with_prices { perform :send_message, content: "Go" }
    assert_equal 150_003, @team.ai_spends.order(:id).first.monthly_micros
  end

  test "one message can't go on long after the end, in either chat" do
    limits per_team: "2"
    [@chat, @team.chats.create!(user: @user, model: @model)].each do |chat|
      AI::Spend.delete_all
      RubyLLM::ActiveRecord::Usage.delete_all
      subscribe(chat_id: chat.id)
      stub_replies(*Array.new(30) { tool_call(:brand_get) }, "Done.", cost: 0.25)
      perform :send_message, content: "Go"
      assert_equal 9, RubyLLM::ActiveRecord::Usage.where(chat: chat).count
      assert_equal 2_250_000, @team.ai_spends.total
    end
    ended = events.find { |e| e["type"] == "turn_end" }
    assert_equal [true, false, "out"], [ended["stopped"], ended["limit"], ended.dig("allowance", "state")]
  end

  test "a loop in the main chat ends after so many steps, and says so" do
    main = @team.chats.create!(user: @user, model: @model)
    subscribe(chat_id: main.id)
    stub_replies(*Array.new(60) { tool_call(:brand_get) }, "Done.")
    perform :send_message, content: "Go"
    assert_equal 41, events(main).count { |e| e["type"] == "tool_call" }
    assert_match(/Stopped after many steps/, events(main).last["html"])
  end

  test "out of AI, an approved action still runs, and the model isn't asked to go on" do
    limits per_team: "2"
    main = @team.chats.create!(user: @user, model: @model)
    subscribe(chat_id: main.id)
    other = create(:campaign, team: @team, subject: "Old one")
    stub_replies tool_call(:campaigns_delete, id: other.id), "Deleted it."
    perform :send_message, content: "Delete the old one"
    calls = RubyLLM::ActiveRecord::Usage.where(chat: main).count
    used 2

    perform :approve, tool_call_id: main.pending_questions.sole.id
    assert_not Campaign.exists?(other.id)
    assert_equal calls, RubyLLM::ActiveRecord::Usage.where(chat: main).count
    assert_match(/data-ai-out.*this month&#39;s AI/m, events(main).last["html"])
    assert_empty main.messages.where(content: "Sorry, that turn errored.")

    AI::Allowance.new(@team).add(1, reference: "stripe:pi_1")
    stub_replies "It's gone."
    perform :send_message, content: "Is it gone?"
    assert_equal "It's gone.", main.messages.order(:id).last.content
  end

  test "the steps of a turn are counted across its approvals" do
    main = @team.chats.create!(user: @user, model: @model)
    old = Array.new(4) { |n| create(:campaign, team: @team, subject: "Old #{n}") }
    current = Llm::Configuration.new(credentials: {}, env: {"ANTHROPIC_API_KEY" => "test-key", "AI_MAX_STEPS" => "2"})
    Llm::Configuration.singleton_class.define_method(:current) { current }
    subscribe(chat_id: main.id)
    stub_replies(*old.map { |c| tool_call(:campaigns_delete, id: c.id) }, "Done.")
    perform :send_message, content: "Delete the old ones"
    # A new connection doesn't start the count again.
    subscribe(chat_id: main.id)
    3.times { perform :approve, tool_call_id: main.reload.pending_questions.sole.id }
    assert_empty Chat.find(main.id).pending_questions
    assert_equal 1, Campaign.where(id: old).count
    assert_match(/Stopped after many steps/, events(main).last["html"])
  end

  test "links show only when there is somewhere to go" do
    notice = {state: "out", message: "Used up."}
    html = ->(**links) { ApplicationController.render(partial: "account/chats/allowance", locals: {notice: {**notice, **links}}) }
    assert_no_match(/<a /, html.call(more: nil, own_key: nil))
    assert_match(/href="\/a".*Get more/, html.call(more: "/a", own_key: nil))
    assert_match(/href="\/b".*Use your own key/, html.call(more: nil, own_key: "/b"))
  end

  test "when the limit can't be checked, nothing runs and the person hears it" do
    limits per_team: "2"
    subscribe(chat_id: @chat.id)
    original = AI::Allowance.instance_method(:settle)
    AI::Allowance.define_method(:settle) { raise ActiveRecord::StatementInvalid, "locked" }
    perform :send_message, content: "Hello"
    assert_equal ["error", "Hello", ChatChannel::NOT_STARTED], transmissions.last.values_at("type", "content", "message")
    assert_empty @chat.messages
    assert_empty ChatReply.all
  ensure
    AI::Allowance.define_method(:settle, original)
  end

  test "the main chat gets the line as HTML" do
    limits per_team: "2"
    used 2
    main = @team.chats.create!(user: @user, model: @model)
    subscribe(chat_id: main.id)
    perform :send_message, content: "Hello"
    assert_match(/data-ai-out.*this month&#39;s AI/m, transmissions.last["html"])
    assert_no_match(/Get more/, transmissions.last["html"])
  end
end
