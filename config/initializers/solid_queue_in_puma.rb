# Only when background jobs run as threads inside Puma. See config/puma.rb.
if ENV["SOLID_QUEUE_IN_PUMA"] == "async"
  require Rails.root.join("lib/solid_queue_stop_fix")
  SolidQueueStopFix.apply!

  # One thread supervises the jobs. Puma doesn't notice if it dies: pages and
  # /up would go on working with no jobs running. So stop Puma, and the
  # container restarts.
  stopping = false
  SolidQueue.on_stop { stopping = true }
  SolidQueue.on_start do |supervisor|
    Thread.new do
      thread = nil
      50.times do
        thread = Thread.list.find { |candidate| candidate.name == supervisor.name }
        break if thread

        sleep 0.1
      end
      sleep 1 while thread&.alive?

      unless stopping
        Rails.logger.error("[jobs] The job supervisor is gone. Stopping Puma so the container restarts.")
        Process.kill(:TERM, Process.pid)
      end
    end
  end
end
