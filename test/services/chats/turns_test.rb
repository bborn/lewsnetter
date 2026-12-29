# frozen_string_literal: true

require "test_helper"

module Chats
  class TurnsTest < ActiveSupport::TestCase
    FakeChat = Struct.new(:id, :user_id)

    # Starts a turn in each chat and keeps them all going while the block runs.
    def holding(chats)
      release = Queue.new
      started = Queue.new
      threads = chats.map do |chat|
        Thread.new do
          Turns.run(chat) do
            started << true
            release.pop
          end
        end
      end
      Timeout.timeout(5) { chats.size.times { started.pop } }
      yield
    ensure
      chats.size.times { release << true }
      threads.each(&:join)
    end

    test "one turn per chat, two per person, and room is left for everyone's live updates" do
      holding([FakeChat.new(1, 1), FakeChat.new(2, 1)]) do
        assert_equal :chat, Turns.run(FakeChat.new(1, 1)) { flunk }
        assert_equal :person, Turns.run(FakeChat.new(3, 1)) { flunk }
        assert_nil Turns.run(FakeChat.new(4, 2)) {}
      end
      assert_nil Turns.run(FakeChat.new(3, 1)) {}

      holding(Array.new(Turns::AT_ONCE) { |i| FakeChat.new(i, i) }) do
        assert_equal :everyone, Turns.run(FakeChat.new(99, 99)) { flunk }
      end
      assert_operator Turns::AT_ONCE + 4, :<=, ActionCable.server.config.worker_pool_size
    end

    test "a turn that fails gives its place back" do
      3.times { assert_raises(RuntimeError) { Turns.run(FakeChat.new(1, 1)) { raise "down" } } }
      assert_nil Turns.run(FakeChat.new(1, 1)) {}
    end
  end
end
