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

  test "when the limit can't be checked, nothing runs and the person hears it" do
    limits per_team: "2"
    subscribe(chat_id: @chat.id)
    original = AI::Allowance.instance_method(:settle)
    AI::Allowance.define_method(:settle) { raise ActiveRecord::StatementInvalid, "locked" }
    perform :send_message, content: "Hello"
    assert_equal ["Sorry, that turn errored."], @chat.messages.pluck(:content)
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
