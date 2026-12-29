# frozen_string_literal: true

module Chats
  # The turns running in this process. A turn holds one of Action Cable's
  # threads until the model is done, and those same threads deliver every live
  # update, so some have to stay free (worker_pool_size in config/application.rb).
  module Turns
    AT_ONCE = 12
    PER_PERSON = 2

    @running = {} # chat id => user id
    @lock = Mutex.new

    # Runs the block, or returns why it can't now: :chat, :person or :everyone.
    def self.run(chat)
      full = @lock.synchronize do
        if @running.key?(chat.id) then :chat
        elsif @running.values.count(chat.user_id) >= PER_PERSON then :person
        elsif @running.size >= AT_ONCE then :everyone
        else
          @running[chat.id] = chat.user_id
          nil
        end
      end
      return full if full

      begin
        yield
      ensure
        @lock.synchronize { @running.delete(chat.id) }
      end
      nil
    end
  end
end
