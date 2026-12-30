# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"
require "support/scripted_agent"

# The agent in the email editor, from a request to what it leaves behind.
class EditorChatChannelTest < ActionCable::Channel::TestCase
  include BlockEmailTools
  include ScriptedAgent

  tests ChatChannel

  setup do
    @campaign = draft
    @chat = @campaign.chats.create!(team: @team, user: @user, model: @model)
    @heading = @campaign.body_blocks["blocks"].find { |b| b["type"] == "heading" }["id"]
    stub_connection current_user: @user
  end

  def join = subscribe(chat_id: @chat.id)

  def edit(text, label: "Changed the heading", **more)
    tool_call(:emails_edit, label: label, revision: revision(@campaign), ops: [{"op" => "update", "id" => @heading, "props" => {"text" => text}}], **more)
  end

  def heading(campaign = @campaign) = campaign.reload.body_blocks["blocks"].find { |b| b["id"] == @heading }["props"]["text"]

  def events(stream = ChatChannel.broadcasting_for(ChatChannel.stream_key(@chat))) = broadcasts(stream).map { |payload| JSON.parse(payload) }

  def email_events = events(EmailChannel.broadcasting_for(EmailChannel.stream_key(@campaign)))

  test "a request changes the email, and tells the panel and any open editor" do
    join
    stub_replies edit("Back in blue"), "I changed the heading."
    perform :send_message, content: "A better heading", selected: [@heading]

    assert_equal "Back in blue", heading
    turn = events.find { |e| e["type"] == "turn_start" }["turn"]
    assert_equal %w[message_full turn_start tool_call tool_result message_start], events.map { |e| e["type"] }.first(5)
    assert_equal [nil, *0...(events.size - 1)], events.map { |e| e["n"] }
    assert_equal [turn], events.map { |e| e["turn"] }.uniq
    assert_equal [turn, false, false], events.last.values_at("turn", "stopped", "limit")
    assert_equal [{"type" => "changed", "revision" => revision(@campaign), "label" => "Changed the heading", "turn" => turn}], email_events
    assert_equal "A better heading", events.find { |e| e["type"] == "message_full" }["content"], "what the editor adds isn't shown"
    assert_empty events.select { |e| e.key?("html") }
  end

  test "an edit that changes nothing is refused, and isn't shown as a step" do
    join
    was = heading
    stub_replies edit(was, label: "Kept the heading calm"), edit("Calm again"), "Calmer now."
    perform :send_message, content: "Calmer"
    assert_equal [false, true], events.select { |e| e["type"] == "tool_result" }.map { |e| e["ok"] }
    assert_match(/change nothing/, @chat.messages.where(role: "tool").order(:id).first.content)
    assert_equal ["Changed the heading"], EmailBlocks::EditorChat.new(@chat).items.select { |i| i[:who] == "step" }.map { |i| i[:label] }
    assert_equal "Calm again", heading
  end

  test "what the agent says before a tool call goes away, live and after a reload" do
    join
    stub_replies aloud("The heading is selected. I'll soften it.", edit("Calm again")), "Calmer now."
    perform :send_message, content: "Calmer"
    assert_equal [true, nil], events.select { |e| e["type"] == "message_end" }.map { |e| e["aside"] }
    assert_equal ["Calmer", "Changed the heading", "Calmer now."], EmailBlocks::EditorChat.new(@chat).items.map { |i| i[:text] || i[:label] }
  end

  test "the agent writes no em dashes into an email that has none, and leaves one that has" do
    join
    stub_replies edit("Back in blue \u2014 at last"), "Done."
    perform :send_message, content: "Better"
    assert_equal "Back in blue, at last", heading

    blocks = @campaign.body_blocks.deep_dup
    blocks["blocks"].find { |b| b["id"] == @heading }["props"]["text"] = "Bowls \u2014 blue"
    @campaign.update!(body_blocks: blocks)
    stub_replies edit("Cups \u2014 blue"), "Done."
    perform :send_message, content: "Cups"
    assert_equal "Cups \u2014 blue", heading
  end

  test "a request says which line it is about and what the person undid, and nothing else gets through" do
    join
    stub_replies "Fine.", "Fine."
    perform :send_message, content: "Shorter", line: "subject", undone: ["Changed the heading", {"x" => 1}, "a" * 200]
    perform :send_message, content: "And?", line: "from", undone: "nothing"
    first, second = @chat.messages.where(role: "user").order(:id).map { |m| JSON.parse(m.content.split(EmailBlocks::EditorChat::CONTEXT).last) }
    assert_equal ["subject", ["Changed the heading", "#{"a" * 77}..."]], first.values_at("selected_line", "undone_by_the_person")
    assert_empty second.keys & %w[selected_line undone_by_the_person]
  end

  test "the agent is told which of the person's words an edit took out" do
    join
    @campaign.body_blocks["blocks"].find { |b| b["id"] == @heading }["props"]["text"] = "Bring an apron"
    @campaign.save!
    stub_replies edit("Back"), "Changed the heading."
    was = heading
    perform :send_message, content: "Shorter"
    result = JSON.parse(@chat.messages.where(role: "tool").last.content)
    assert_equal [was], result["words_removed"]
  end

  test "the agent gets the email once, and again only when it isn't what it saw last" do
    join
    stub_replies "Fine as it is."
    perform :send_message, content: "What do you think?", selected: [@heading, "not an id!"]
    first = @chat.messages.where(role: "user").last.content
    context = JSON.parse(first.split(EmailBlocks::EditorChat::CONTEXT).last)
    assert_equal [@heading], context["selected_blocks"]
    assert_equal revision(@campaign), context.dig("email", "revision")

    stub_replies edit("Two"), "Done."
    perform :send_message, content: "Change it"
    stub_replies "Yes."
    perform :send_message, content: "Sure?"
    assert_match(/Not changed since/, @chat.messages.where(role: "user").reorder(:id).last.content, "its own edit is no news")

    @campaign.update!(subject: "Someone else was here")
    perform :send_message, content: "And now?"
    assert_match(/Someone else was here/, @chat.messages.where(role: "user").reorder(:id).last.content)
  end

  test "it can change no other email, whatever it asks for" do
    other = draft(subject: "Another draft")
    before = other.attributes
    join
    stub_replies edit("Mine now", id: other.id), "Done."
    perform :send_message, content: "Go"

    assert_equal before, other.reload.attributes
    assert_equal "Mine now", heading
  end

  test "it has the tools for emails and nothing that sends, deletes or reads subscribers" do
    tools = EmailBlocks::EditorChat.new(@chat).tools(@ctx)
    assert_equal EmailBlocks::EditorChat::TOOLS.sort, tools.map { |tool| tool.new.name }.sort
    schema = tools.find { |tool| tool.new.name == "emails_edit" }.new.parameters_schema.deep_stringify_keys
    refute_includes schema["properties"].keys, "id"
    refute_includes schema["required"], "id"
  end

  test "it can't read the email as one real subscriber" do
    reader = @team.subscribers.create!(email: "ada@example.com", name: "Ada", external_id: "a1", subscribed: true)
    @campaign.update!(subject: "For {{ email }}")
    preview = EmailBlocks::EditorChat.new(@chat).tools(@ctx).find { |tool| tool.new.name == "emails_preview" }.new
    refute_includes preview.parameters_schema.to_json, "subscriber_id"

    join
    [{subscriber_id: reader.id}, {subscriber_id: nil}].each do |asked|
      stub_replies tool_call(:emails_preview, **asked), "I can't."
      perform :send_message, content: "Show it as Ada"
    end
    stub_replies tool_call(:emails_preview), "There."
    perform :send_message, content: "Show it"

    results = events.select { |e| e["type"] == "tool_result" }
    assert_equal [false, false, true], results.map { |e| e["ok"] }
    assert_match(/subscriber_id can't be used here/, results.first["result_excerpt"])
    refute_match(/ada@example/, @chat.messages.pluck(:content).join)
  end

  test "a brand change waits for a yes" do
    join
    stub_replies tool_call(:brand_update, colors: {"primary" => "#112233"}), "Your brand is blue now."
    perform :send_message, content: "Make our brand blue"
    assert_nil BrandKit.find_by(team: @team)
    ask = events.find { |e| e["type"] == "approval_request" }
    assert_match(/Change the brand's colors/, ask["summary"])
    assert_equal ["ask"], EmailBlocks::EditorChat.new(@chat.reload).items.last(1).map { |item| item[:who] }

    perform :approve, tool_call_id: ask["tool_call_id"]
    assert_equal "#112233", BrandKit.find_by(team: @team).look.dig("colors", "primary")
    assert_equal 1, events.select { |e| e["type"] == "turn_start" }.map { |e| e["turn"] }.uniq.size, "the answer belongs to the same turn"
  end

  test "the limits of every chat hold here, and stop works at any time" do
    join
    stub_replies tool_call(:brand_update, colors: {primary: "#0f6b4f"}), "Done."
    perform :send_message, content: "Make our brand green"
    pending = @chat.pending_questions.sole

    long = "a" * (ChatChannel::MAX_LENGTH + 1)
    perform :send_message, content: long
    assert_equal ["error", long], transmissions.last.values_at("type", "content")

    working(@chat) do
      perform :send_message, content: "One more thing"
      assert_equal ["error", "One more thing"], transmissions.last.values_at("type", "content")

      perform :approve, tool_call_id: pending.id
      assert_equal %w[error approval_request], transmissions.last(2).map { |t| t["type"] }
      assert_equal pending.id, transmissions.last["tool_call_id"]
      assert_match(/#0f6b4f/, transmissions.last["summary"])
      refute transmissions.last.key?("html")
      assert_nil BrandKit.find_by(team: @team), "the answer waits too"

      refused = transmissions.size
      perform :stop
      assert_equal refused, transmissions.size
      assert ChatReply.sole.stopped
    end

    # The brand is this team's as it is now, not as it was when the chat opened.
    Team.find(@team.id).update!(name: "Renamed")
    perform :approve, tool_call_id: pending.id
    assert_equal "#0f6b4f", BrandKit.find_by(team: @team).look.dig("colors", "primary")
    result = JSON.parse(@chat.messages.where(role: "tool").last.content)
    assert_equal "Renamed", result.dig("brand", "name")
  end

  test "stop ends the turn, and what was changed stays" do
    join
    stub_replies edit("Changed"), "A long answer that someone stops halfway through", interval: 0.4
    asking = Thread.new { subscription.send_message({"content" => "Go"}) }
    Timeout.timeout(10) { sleep 0.05 until events.any? { |e| e["type"] == "chunk" } }
    other = ChatChannel.new(connection, "{}", {chat_id: @chat.id})
    other.instance_variable_set(:@chat, Chat.find(@chat.id))
    other.stop
    Timeout.timeout(10) { asking.join }

    assert_equal ["turn_end", true], events.last.values_at("type", "stopped")
    assert_equal "Changed", heading
    refute_match(/errored/, @chat.messages.pluck(:content).join)
    stub_replies "Hello again."
    perform :send_message, content: "Still there?"
    assert_equal "Hello again.", @chat.messages.reorder(:id).last.content
  end

  test "a turn that never finishes is stopped" do
    join
    stub_replies tool_call(:brand_get)
    perform :send_message, content: "Go"

    assert_equal [true, true], events.last.values_at("stopped", "limit")
    assert_operator events.count { |e| e["type"] == "tool_call" }, :<=, Llm::Configuration::DEFAULT_MAX_STEPS + 1
  end

  test "a scheduled email stays as the person left it" do
    @campaign.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    before = heading
    join
    stub_replies edit("Sneaky"), "I can't change it while it's scheduled."
    perform :send_message, content: "Go"

    assert_equal before, heading
    assert_equal [false], events.select { |e| e["type"] == "tool_result" }.map { |e| e["ok"] }
    assert_empty email_events
    assert_equal %w[you agent], EmailBlocks::EditorChat.new(@chat).items.map { |item| item[:who] }, "a refused try isn't shown"
  end

  test "a failed reply says so and ends the turn" do
    join
    stub_replies RubyLLM::ServerError.new("down")
    perform :send_message, content: "Go"
    assert_includes events.map { |e| e["type"] }, "turn_end"
    assert_match(/errored/, events.rfind { |e| e["type"] == "message_full" }["content"])
  end

  test "the chat closes with the role and the membership, not with the switch for new emails" do
    @team.update!(email_builder_enabled: false)
    join
    assert subscription.confirmed?
    assert_includes EmailBlocks::EditorChat.new(@chat).tools(@ctx).map { |tool| tool.new.name }, "emails_edit"

    create(:membership, team: @team, user: create(:onboarded_user), role_ids: ["admin"])
    @user.memberships.find_by(team: @team).update!(role_ids: [])
    perform :send_message, content: "Go"
    assert_empty @chat.messages.where(role: "user")
  end
end
