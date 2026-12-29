# frozen_string_literal: true

# Solid Queue 1.4.0 runs inside Puma with SOLID_QUEUE_IN_PUMA=async. When Puma
# stops, it puts the running jobs back in the queue before it stops the threads
# that run them. The same process can then start a job a second time beside
# itself, and the job is lost when the process ends.
#
# The first line is the open fix, https://github.com/rails/solid_queue/pull/845.
# Delete this file once we are on a release that has it.
#
# The rest is the extra wait. A worker gives its unfinished jobs back when
# shutdown_timeout is over. The supervisor stops waiting at that same moment and
# ends the process, often before the worker has done it. Those jobs would be
# marked failed five minutes later and never run. (1.7.1 fixed this part.) One
# second was too short on a busy server. The wait ends once the worker is done.
#
# Puma calls stop inside its signal handler, where Ruby allows no locks. A stop
# hook that takes one (RubyLLM's does) raises, and Puma exits without stopping
# the jobs at all. So stop runs in a thread of its own.
#
# OwnWorker is about the question a long job asks as it goes: is my worker
# stopping? A campaign then hands the rest over. Solid Queue has one answer for
# the whole process, and once a worker has stopped it is yes for good. That
# suits a process per worker. Here a worker thread that dies is replaced and the
# app runs on, so a job looks at the threads that run it instead. This part has
# to stay until Solid Queue does that itself.
module SolidQueueStopFix
  EXTRA_WAIT = 10 # seconds
  USED = %i[terminate_gracefully perform_graceful_termination process_instances all_processes_terminated? standalone?].freeze

  def self.apply!
    supervisor = SolidQueue::AsyncSupervisor
    missing = USED.reject { |name| supervisor.method_defined?(name) || supervisor.private_method_defined?(name) }
    missing << :executor unless SolidQueue::Pool.private_method_defined?(:executor)
    raise "lib/solid_queue_stop_fix.rb doesn't fit this version of Solid Queue: no #{missing.join(", ")}" if missing.any?

    supervisor.before_shutdown :terminate_gracefully, unless: :standalone?
    supervisor.prepend(self)
    OwnWorker.apply!
  end

  module OwnWorker
    KEY = :solid_queue_pool

    Tagged = Struct.new(:execution, :pool) do
      def perform
        Thread.current[KEY] = pool
        execution.perform
      ensure
        Thread.current[KEY] = nil
      end
    end

    module Pool
      def post(execution) = super(Tagged.new(execution, self))

      def stopping? = !executor.running?
    end

    module Adapter
      def stopping? = !!Thread.current[KEY]&.stopping?
    end

    def self.apply!
      SolidQueue::Pool.prepend(Pool)
      ActiveJob::QueueAdapters::SolidQueueAdapter.prepend(Adapter)
    end
  end

  def stop
    return super if standalone?

    Thread.new { super }.join
  end

  private

  def perform_graceful_termination
    return super if standalone?

    process_instances.values.each(&:stop)
    SolidQueue::Timer.wait_until(SolidQueue.shutdown_timeout + EXTRA_WAIT, -> { all_processes_terminated? })
  end
end
