# frozen_string_literal: true

module EmailBlocks
  # A lock that threads get in the order they asked. With a Mutex, a thread that
  # asks again straight away can keep getting it before the ones waiting.
  class FairLock
    def initialize
      @mutex = Mutex.new
      @line = []
      @pid = Process.pid
    end

    def synchronize
      turn = ConditionVariable.new
      @mutex.synchronize do
        # The threads waiting in the parent don't exist in a forked child.
        @line, @pid = [], Process.pid unless @pid == Process.pid
        @line << turn
        turn.wait(@mutex) until @line.first.equal?(turn)
      end
      yield
    ensure
      # A thread stopped halfway through this would never let anyone else in.
      Thread.handle_interrupt(Object => :never) do
        @mutex.synchronize do
          @line.delete(turn)
          @line.first&.signal
        end
      end
    end
  end
end
