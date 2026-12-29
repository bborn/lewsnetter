# frozen_string_literal: true

require "test_helper"
require "socket"
require "support/block_email_tools"
require "support/scripted_agent"

# What really goes to the provider, seen by a stand-in for it: every request
# marks what can be read back next time, and starts with the one before it.
class ChatCachingTest < ActionCable::Channel::TestCase
  include BlockEmailTools
  include ScriptedAgent

  tests ChatChannel

  setup do
    @campaign = draft
    @heading = @campaign.body_blocks["blocks"].find { |b| b["type"] == "heading" }["id"]
    stub_connection current_user: @user
    @requests = []
    @answers = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { loop { answer(@server.accept) } }
    @saved = %i[anthropic_api_key anthropic_api_base].index_with { |option| RubyLLM.config.public_send(option) }
    RubyLLM.config.anthropic_api_key = "test-key"
    RubyLLM.config.anthropic_api_base = "http://127.0.0.1:#{@server.addr[1]}"
  end

  teardown do
    @thread.kill
    @server.close
    @saved.each { |option, value| RubyLLM.config.public_send(:"#{option}=", value) }
  end

  def answer(socket)
    length = 0
    while (line = socket.gets) && line != "\r\n"
      length = line.split(":").last.to_i if line.downcase.start_with?("content-length:")
    end
    @requests << JSON.parse(socket.read(length))
    body = events(@answers.shift).map { |event| "event: #{event[:type]}\ndata: #{event.to_json}\n\n" }.join
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  ensure
    socket.close
  end

  def events(content)
    tool = content.is_a?(Hash)
    block = tool ? {type: "tool_use", id: "toolu_#{@requests.size}", name: "emails_edit", input: {}} : {type: "text", text: ""}
    delta = tool ? {type: "input_json_delta", partial_json: content.to_json} : {type: "text_delta", text: content}
    usage = {input_tokens: 12, output_tokens: 1, cache_read_input_tokens: (@requests.size > 1) ? 3400 : 0, cache_creation_input_tokens: 50}
    [
      {type: "message_start", message: {id: "msg_#{@requests.size}", type: "message", role: "assistant", model: "claude-sonnet-4-6", content: [], usage: usage}},
      {type: "content_block_start", index: 0, content_block: block},
      {type: "content_block_delta", index: 0, delta: delta},
      {type: "content_block_stop", index: 0},
      {type: "message_delta", delta: {stop_reason: tool ? "tool_use" : "end_turn"}, usage: {output_tokens: 9}},
      {type: "message_stop"}
    ]
  end

  def say(chat, *answers, content:)
    @answers.concat(answers)
    subscribe(chat_id: chat.id) unless subscription
    perform :send_message, content: content
  end

  def assert_builds_on_the_last(requests)
    requests.each do |request|
      assert_equal({"type" => "ephemeral"}, request["cache_control"])
      assert_equal({"type" => "ephemeral"}, request["system"].last["cache_control"])
    end
    requests.each_cons(2) do |before, after|
      assert_equal before.slice("model", "tools", "system").to_json, after.slice("model", "tools", "system").to_json
      assert_equal before["messages"].to_json, after["messages"].first(before["messages"].size).to_json
      assert_operator after["messages"].size, :>, before["messages"].size
    end
  end

  test "each request of an editor chat starts with the whole one before it" do
    chat = @campaign.chats.create!(team: @team, user: @user, model: @model)
    edit = {label: "Changed it", revision: revision(@campaign), ops: [{op: "update", id: @heading, props: {text: "Back in blue"}}]}
    say chat, edit, "Changed the heading.", content: "A better heading"
    @campaign.update!(subject: "The person was here")
    say chat, "Yes.", content: "Is it good?"

    assert_equal 3, @requests.size
    assert_builds_on_the_last @requests
    assert_equal "Back in blue", @campaign.reload.body_blocks["blocks"].find { |b| b["id"] == @heading }["props"]["text"]
    assert_equal [0, 3400, 3400], chat.reload.ruby_llm_usages.order(:id).pluck(:cache_read_tokens)
  end

  test "so does the main chat" do
    say Chat.create!(team: @team, user: @user, model: @model), "Hello.", content: "Hi"
    perform_again = -> { say(nil, "Fine.", content: "How are you?") }
    perform_again.call
    assert_equal 2, @requests.size
    assert_builds_on_the_last @requests
  end
end
