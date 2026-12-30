# Gives a new job to replies whose worker died, or that never got one.
class UnfinishedRepliesJob < ApplicationJob
  def perform
    ChatReply.where(message_id: nil, updated_at: ..1.minute.ago).delete_all
    ChatReply.find_each { |reply| ChatReplyJob.perform_later(reply.id) if reply.forgotten? }
  end
end
