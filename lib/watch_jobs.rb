# Rack middleware: starts a thread in each web process that runs JobWatch.check
# once a minute. No request waits for it and it can't fail one, so /up keeps
# answering while the jobs stand still.
#
# The first request starts it, because Puma forks its workers after loading the
# app, and threads don't come along. A deploy always asks for /up once.
class WatchJobs
  EVERY = 60
  # One failed look can be a busy database. This many in a row is a problem of
  # its own: without the queue's database there are no jobs either.
  FAILURES = 5

  def initialize(app)
    @app = app
    @started = now
    @starting = Mutex.new
    @failures = 0
  end

  def call(env)
    start unless @thread&.alive?
    @app.call(env)
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def start
    return unless @starting.try_lock
    begin
      @thread = Thread.new { watch } unless @thread&.alive?
    ensure
      @starting.unlock
    end
  rescue ThreadError => e
    Rails.logger.error("[JobWatch] #{e.message}")
  end

  def watch
    loop do
      sleep EVERY
      check
    end
  end

  def check
    Rails.application.executor.wrap { JobWatch.check(up_for: now - @started) }
    @failures = 0
  rescue => e
    @failures += 1
    Rails.logger.error("[JobWatch] couldn't check the background jobs: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if @failures == FAILURES && JobWatch.sentry?
  end
end
