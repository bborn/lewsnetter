# Runs one reply of the agent (ChatReply), so it doesn't take up the web server
# and goes on after a deploy. It has a worker of its own (config/queue.yml).
class ChatReplyJob < ApplicationJob
  queue_as :replies

  class Failed < StandardError; end

  def perform(reply_id)
    reply = ChatReply.find_by(id: reply_id)
    return if reply.nil?

    # A worker thread that is replaced while the app runs on leaves this set.
    ignore_stopping = queue_adapter.stopping?
    result = Chats::Runner.new(reply, stopping: -> { !ignore_stopping && queue_adapter.stopping? }).call
    self.class.perform_later(reply_id) if result == :handed_over
  rescue => e
    # Solid Queue saves what an error says, and that can repeat the conversation.
    raise Failed, e.class.name, e.backtrace, cause: nil
  end
end
