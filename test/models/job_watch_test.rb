require "test_helper"
require Rails.root.join("lib/watch_jobs").to_s

class JobWatchTest < ActiveSupport::TestCase
  setup do
    @told = told = []
    @original = Sentry.method(:capture_message)
    Sentry.define_singleton_method(:capture_message) { |message, **options| told << [message, options[:level], options.dig(:extra, :details)] }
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
    every_minute("ScheduledCampaignDispatchJob")
    3.times { check }
    travel 1.hour
    every_minute("ScheduledCampaignDispatchJob")
    check
    assert_equal [["Background jobs have stopped", :error, "SequenceDispatchJob hasn't finished in the last 5 minutes"]], @told

    every_minute
    2.times { check }
    assert_equal ["Background jobs are running again", :info], @told.last.first(2)
    assert_match(/stopped at .*SequenceDispatchJob/, @told.last.last)
    travel 6.minutes
    check
    assert_equal 3, @told.size, "a new one is reported again"
  end

  test "a job that fails each time counts as stopped" do
    travel 6.minutes
    JobWatch::EVERY_MINUTE.each { job(it) }
    check
    assert_match(/ScheduledCampaignDispatchJob hasn't finished.* and SequenceDispatchJob/, @told.sole.last)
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
    assert_equal "nothing in the queue sequences has finished in the last 5 minutes, and jobs are waiting", @told.sole.last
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
    assert_equal "jobs that are due aren't being started", @told.sole.last
  end

  test "two processes that notice at once report it once" do
    travel 6.minutes
    rows = Array.new(2) { JobWatch.find_by(id: 1) || JobWatch.create!(id: 1) }
    rows.each { it.report!("stopped") }
    rows = Array.new(2) { JobWatch.find(1) }
    rows.each(&:over!)
    assert_equal [:error, :info], @told.map(&:second)
  end

  test "the jobs it watches do run every minute" do
    schedule = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/recurring.yml"))["production"].values
    assert_equal JobWatch::EVERY_MINUTE.sort, schedule.select { it["schedule"] == "every minute" }.pluck("class").sort
  end

  test "a request starts the check once a minute, doesn't wait for it, and never fails by it" do
    clock = 1000.0
    app = WatchJobs.new(->(_) { [200, {}, ["ok"]] })
    app.define_singleton_method(:now) { clock }
    app.instance_variable_set(:@started, clock)
    app.instance_variable_get(:@next).set(clock + 60)
    asked = Queue.new
    original = JobWatch.method(:check)
    JobWatch.define_singleton_method(:check) { |up_for:| (asked << up_for) && raise("the database is busy") }

    assert_equal 200, app.call({}).first
    clock += 59
    app.call({})
    assert_empty asked
    clock += 1
    2.times { assert_equal 200, app.call({}).first }
    assert_equal 60.0, asked.pop(timeout: 5)
    clock += 60
    app.call({})
    assert_equal 120.0, asked.pop(timeout: 5)
    assert_empty asked
  ensure
    JobWatch.define_singleton_method(:check, original)
  end
end
