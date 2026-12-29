# frozen_string_literal: true

module EmailBlocks
  # Every compile comes through here. One Node process is shared, because that
  # is fast, and everyone waits while it works, so it is only for emails that
  # compile quickly. A slower one gets a process of its own, where it holds up
  # nobody else, and its campaign or template goes straight there for a while.
  # Both run the same files, so the email is the same.
  module Compiler
    OWN_TIMEOUT = 10
    REMEMBER_FOR = 1.hour
    MAX_REMEMBERED = 500

    @slow = {}
    @lock = Mutex.new

    class << self
      # `source` is what the author wrote, before anyone's details are filled in.
      # Raises what its own process raised when that can't do it either.
      def call(request, source:)
        unless slow?(source)
          begin
            return Worker.instance.call(request)
          rescue Worker::Unavailable, Worker::TooSlow => e
            Rails.logger.warn("[EmailBlocks::Compiler] trying in a process of its own: #{e.message}")
          end
        end
        call_alone(request, source)
      end

      private

      def call_alone(request, source)
        worker = Worker.new(timeout: OWN_TIMEOUT)
        reply = worker.call(request)
        # Quick here means the machine was busy just then, not that it is slow.
        remember(source, worker.seconds > Worker::TIMEOUT)
        reply
      rescue Worker::TooSlow, Worker::Died
        remember(source, true)
        raise
      ensure
        worker&.stop
      end

      def slow?(source)
        @lock.synchronize { (@slow[source.hash] || 0) > now }
      end

      def remember(source, slow)
        @lock.synchronize do
          @slow.delete(source.hash)
          @slow[source.hash] = now + REMEMBER_FOR if slow
          @slow.shift if @slow.size > MAX_REMEMBERED
        end
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
