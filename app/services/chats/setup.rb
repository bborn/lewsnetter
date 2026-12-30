# frozen_string_literal: true

module Chats
  # Puts a saved chat on the key and the model its next step uses. Before
  # anything else, because the first thing asked of a chat builds it, and that
  # needs a key.
  module Setup
    # Returns the chat, which is a fresh copy.
    def self.ready(chat, access)
      chat = Chat.find(chat.id)
      model = access.model_for(chat)
      chat.with_context(access.context)
      chat.with_model(model) if model
      chat
    end
  end
end
