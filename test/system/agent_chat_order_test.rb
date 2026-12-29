require "application_system_test_case"

# The chat panel shows a reply in the order it was written, even when Action
# Cable delivers its events in another.
class AgentChatOrderTest < ApplicationSystemTestCase
  test "words that arrive out of order are shown in order" do
    user = FactoryBot.create(:onboarded_user)
    model = RubyLLM::ActiveRecord::Model.create!(model_id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", provider: "anthropic")
    chat = user.current_team.chats.create!(user: user, model: model)
    login_as(user, scope: :user)
    visit account_chat_path(chat)
    stream = ChatChannel.broadcasting_for(ChatChannel.stream_key(chat))
    Timeout.timeout(10) { sleep 0.05 until ActionCable.server.pubsub.send(:subscriber_map).instance_variable_get(:@subscribers).key?(stream) }

    send_event = lambda do |n, **event|
      ActionCable.server.broadcast(stream, {**event, chat_id: chat.id, turn: "a1", n: n})
      sleep 0.1
    end
    send_event.call(0, type: "message_start", message_id: 1, role: "assistant")
    send_event.call(3, type: "chunk", message_id: 1, content_delta: "bowls ")
    send_event.call(1, type: "chunk", message_id: 1, content_delta: "The ")
    send_event.call(2, type: "chunk", message_id: 1, content_delta: "blue ")
    assert_selector "[data-stream-content]", text: "The blue bowls"

    send_event.call(5, type: "message_end", message_id: 1, html: "<p class='final'>The blue bowls are back.</p>")
    send_event.call(4, type: "chunk", message_id: 1, content_delta: "are back.")
    assert_selector ".final", text: "The blue bowls are back.", count: 1
    assert_no_selector "[data-stream-content]"
  end
end
