# Rack middleware: about once a minute, a request also starts JobWatch.check in
# a thread of its own. Nobody waits for it and it can't fail the request, so
# /up keeps answering while the jobs stand still. A health check that asks for
# /up is what keeps it going when there are no visitors.
#
# Not a thread that lives on, because Puma forks its workers after loading the
# app, and threads don't come along.
class WatchJobs
  EVERY = 60

  def initialize(app)
    @app = app
    @started = now
    @next = Concurrent::AtomicReference.new(@started + EVERY)
  end

  def call(env)
    check if due?
    @app.call(env)
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # True for one request a minute.
  def due?
    at = @next.get
    now >= at && @next.compare_and_set(at, now + EVERY)
  end

  def check
    up_for = now - @started
    Thread.new do
      Rails.application.executor.wrap { JobWatch.check(up_for: up_for) }
    rescue => e
      Rails.logger.error("[JobWatch] couldn't check the background jobs: #{e.class}: #{e.message}")
    end
  rescue ThreadError => e
    Rails.logger.error("[JobWatch] #{e.message}")
  end
end
