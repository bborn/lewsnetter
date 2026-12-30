# frozen_string_literal: true

module Chats
  # Closes the calls of a chat that have no result yet, so none of them ever
  # runs: those that wait for a Yes, and those that got one but didn't start.
  # The chat must not have its tools, or the ones that need no Yes would run.
  module OpenCalls
    def self.any?(chat) = rows(chat).exists?

    # Returns the ids of the calls that were waiting for a Yes.
    def self.close(chat, note)
      return [] unless any?(chat)

      waiting = chat.pending_questions.select(&:approval?)
      waiting.each { |question| chat.decline(question, note) }
      rows(chat).where(approval: %w[approved remembered]).update_all(approval: "denied")
      chat.run_tools
      waiting.map(&:id)
    end

    # Those of the turn the chat is in. The provider hears that older ones never
    # finished.
    def self.rows(chat)
      since = chat.messages.reorder(nil).where(role: "user").maximum(:id).to_i
      RubyLLM::ActiveRecord::ToolCall.where(result_id: nil, message_type: "Message", message_id: chat.messages.reorder(nil).where("messages.id > ?", since).select(:id))
    end
  end
end
