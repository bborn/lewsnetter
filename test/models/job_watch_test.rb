require "test_helper"
require Rails.root.join("lib/watch_jobs").to_s

class JobWatchTest < ActiveSupport::TestCase
  setup do
    @told = told = []
    @original = Sentry.method(:capture_message)
    Sentry.define_singleton_method(:capture_message) { |message, **options| told << [message, options[:level], options.dig(:extra, :details), options[:fingerprint]] }
    @original_sentry = JobWatch.method(:sentry?)
    JobWatch.define_singleton_method(:sentry?) { true }
    freeze_time
    every_minute
  end

  teardown do
    Sentry.define_singleton_method(:capture_message, @original)
    JobWatch.define_singleton_method(:sentry?, @original_sentry)
  end

  def job(name, queue: "default", **times) = SolidQueue::Job.insert!({class_name: name, queue_name: queue, created_at: Time.current, updated_at: Time.current, **times}).then { SolidQueue::Job.last }

  def every_minute(*names) = (names.presence || JobWatch::EVERY_MINUTE).each { job(it, finished_at: Time.current) }

  def check(up_for: 1.hour) = JobWatch.check(up_for: up_for)

  test "says once that a job that runs every minute has stopped, and once that it runs again" do
    check
    travel 5.minutes
    check
    assert_empty @told, "still just in time"

    travel 1.second
    every_minute("ScheduledCampaignDispatchJob", "UnfinishedRepliesJob")
    3.times { check }
    travel 1.hour
    every_minute("ScheduledCampaignDispatchJob", "UnfinishedRepliesJob")
    check
    assert_equal [["Background jobs are stuck or far behind", :error, "SequenceDispatchJob hasn't finished in the last 5 minutes. Running now: nothing"]], @told.map { it.first(3) }

    every_minute
    2.times { check }
    assert_equal ["Background jobs are running again", :info], @told.last.first(2)
    assert_match(/reported at .*SequenceDispatchJob/, @told.last.third)
    travel 6.minutes
    check
    assert_equal 3, @told.size, "a new one is reported again"
    assert_equal [true, false], [@told[0].last == @told[1].last, @told[0].last == @told[2].last], "as an issue of its own in Sentry"
  end

  test "says it again when something else stops too, and that it's over when all of it runs" do
    travel 6.minutes
    every_minute("ScheduledCampaignDispatchJob", "UnfinishedRepliesJob")
    2.times { check }
    assert_equal 1, @told.size

    travel 3.days
    3.times { check }
    assert_equal 2, @told.size
    assert_match(/ScheduledCampaignDispatchJob hasn't.* SequenceDispatchJob hasn't/, @told.last.third)

    every_minute("ScheduledCampaignDispatchJob", "UnfinishedRepliesJob")
    check
    travel 6.minutes
    check
    assert_equal 2, @told.size, "one that comes and goes is reported once"
    every_minute
    check
    assert_equal ["Background jobs are running again", 3], [@told.last.first, @told.size]
  end

  test "says which jobs are running, so that a busy worker can be told from a hung one" do
    import = job("ImportSubscribersJob")
    SolidQueue::ClaimedExecution.insert!({job_id: import.id, created_at: Time.current})
    travel 6.minutes
    check
    assert_includes @told.sole.third, "Running now: ImportSubscribersJob from #{6.minutes.ago.utc.iso8601}"
  end

  test "a job that fails each time counts as stopped" do
    travel 6.minutes
    JobWatch::EVERY_MINUTE.each { job(it) }
    check
    assert_match(/ScheduledCampaignDispatchJob hasn't finished.* SequenceDispatchJob/, @told.sole.third)
  end

  test "a new process waits for the worker, and doesn't call an old problem solved" do
    travel 6.minutes
    check(up_for: 4.minutes)
    assert_empty @told
    check
    check(up_for: 1.minute)
    assert_equal 1, @told.size
  end

  test "jobs that wait too long, unless their queue moves" do
    waiting = job("SequenceStepSendJob", queue: "sequences")
    SolidQueue::ReadyExecution.insert!({job_id: waiting.id, queue_name: "sequences", created_at: Time.current})
    travel 6.minutes
    every_minute
    done = job("SequenceStepSendJob", queue: "sequences", finished_at: 1.minute.ago)
    check
    assert_empty @told

    done.update_columns(finished_at: 10.minutes.ago)
    check
    assert_includes @told.sole.third, "nothing in the queue sequences has finished in the last 5 minutes, and jobs are waiting"
  end

  test "jobs whose time has come but that nobody starts" do
    later = job("SendCampaignJob", queue: "campaigns")
    SolidQueue::ScheduledExecution.insert!({job_id: later.id, queue_name: "campaigns", scheduled_at: 1.minute.from_now, created_at: Time.current})
    travel 5.minutes
    every_minute
    check
    assert_empty @told
    travel 2.minutes
    check
    assert_includes @told.sole.third, "jobs that are due aren't being started"
  end

  test "two processes that notice at once report it once" do
    travel 6.minutes
    rows = Array.new(2) { JobWatch.find_by(id: 1) || JobWatch.create!(id: 1) }
    rows.each { it.report!(["stopped"]) }
    rows = Array.new(2) { JobWatch.find(1) }
    rows.each(&:over!)
    assert_equal [:error, :info], @told.map(&:second)
  end

  test "the jobs it watches do run every minute" do
    schedule = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/recurring.yml"))["production"].values
    assert_equal JobWatch::EVERY_MINUTE.sort, schedule.select { it["schedule"] == "every minute" }.pluck("class").sort
  end

  test "the first request starts one thread that keeps checking, and never fails by it" do
    app = WatchJobs.new(->(_) { [200, {}, ["ok"]] })
    asked = Queue.new
    app.define_singleton_method(:watch) { loop { check || sleep(0.01) } }
    original = JobWatch.method(:check)
    JobWatch.define_singleton_method(:check) { |up_for:| (asked << [Thread.current, up_for]) && raise("the database is busy") }

    answers = Array.new(8) { Thread.new { app.call({}).first } }.map(&:value)
    assert_equal [200], answers.uniq
    seen = Array.new(4) { asked.pop(timeout: 5) }
    assert_equal 1, seen.map(&:first).uniq.size
    assert_equal seen.map(&:last).sort, seen.map(&:last)

    seen.first.first.kill.join
    asked.clear
    app.call({})
    assert_not_equal seen.first.first, asked.pop(timeout: 5).first, "a new thread when it's gone"
  ensure
    app.instance_variable_get(:@thread)&.kill&.join
    JobWatch.define_singleton_method(:check, original)
  end

  test "a check that keeps failing is reported once" do
    reports = []
    original_exception = Sentry.method(:capture_exception)
    Sentry.define_singleton_method(:capture_exception) { |error, **| reports << error.message }
    original = JobWatch.method(:check)
    broken = true
    JobWatch.define_singleton_method(:check) { |up_for:| raise "no such table" if broken }
    app = WatchJobs.new(nil)
    4.times { app.send(:check) }
    assert_empty reports
    3.times { app.send(:check) }
    assert_equal ["no such table"], reports
    broken = false
    app.send(:check)
    broken = true
    5.times { app.send(:check) }
    assert_equal 2, reports.size
  ensure
    JobWatch.define_singleton_method(:check, original)
    Sentry.define_singleton_method(:capture_exception, original_exception)
  end
end
