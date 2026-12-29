# frozen_string_literal: true

require "test_helper"
require "net/http"
require "open3"
require "sqlite3"
require "tmpdir"

# SOLID_QUEUE_IN_PUMA=async, with a real Puma that gets a real SIGTERM.
class OneProcessTest < ActiveSupport::TestCase
  RACKUP = "test/support/one_process.ru"
  SETTINGS = {"SOLID_QUEUE_IN_PUMA" => "async", "WEB_CONCURRENCY" => nil, "RAILS_ENV" => "test",
              "SOLID_QUEUE_SKIP_RECURRING" => "true", "PIDFILE" => nil}.freeze

  setup do
    @dir = Dir.mktmpdir
    @notes = File.join(@dir, "notes")
    FileUtils.touch(@notes)
    @port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    @number = "#{ENV["TEST_ENV_NUMBER"]}_puma#{Process.pid}"
    @files = ActiveRecord::Base.configurations.configs_for(env_name: "test").to_h do |config|
      original = Rails.root.join(config.database).to_s
      suffix = (config.name == "primary") ? "" : "_#{config.name}"
      [config.name, original.delete_suffix("#{ENV["TEST_ENV_NUMBER"]}#{suffix}.sqlite3") + "#{@number}#{suffix}.sqlite3"].tap do |_, copy|
        SQLite3::Database.new(original) { |db| db.execute("VACUUM INTO ?", [copy]) }
      end
    end
  end

  teardown do
    Process.kill(:KILL, @pid) if @pid
    @files&.each_value { |file| FileUtils.rm_f(Dir["#{file}*"]) }
    FileUtils.rm_rf(@dir)
  end

  test "a stop lets a short job finish, and puts a long one back only when its time is up" do
    boot
    visit "/enqueue/short/2"
    visit "/enqueue/long/60"
    wait_for("both jobs") { notes.grep(/start/).size == 2 }
    stopped_after = stop

    assert_equal ["start short", "end short"], notes.grep(/short/)
    assert_equal 1, notes.count("start long"), "the long job started again beside itself"
    # Given back at 5 seconds; the process is gone moments later.
    assert_operator notes.count("put-back long"), :<=, 20
    assert_operator stopped_after, :<, 12
    assert_equal [["long"]], queue("select json_extract(arguments, '$.arguments[0]') from solid_queue_jobs where finished_at is null")
    assert_equal [[1]], queue("select count(*) from solid_queue_ready_executions")
    assert_empty queue("select id from solid_queue_claimed_executions union select id from solid_queue_processes")

    boot
    wait_for("the long job to run again") { notes.count("start long") == 2 }
    assert_empty queue("select id from solid_queue_failed_executions")
  end

  test "a dead worker is replaced, and a dead supervisor stops Puma" do
    boot
    workers = -> { queue("select count(*) from solid_queue_processes where kind = 'Worker'") }
    assert_equal [[2]], workers.call
    visit "/kill/worker-"
    wait_for("two more workers") { workers.call == [[4]] } # the dead ones' rows stay
    visit "/enqueue/after/0"
    wait_for("a job on the new worker") { notes.include?("end after") }

    visit "/kill/supervisor"
    refute wait_for_exit.success?
  end

  test "a job hands over when its own worker stops, also after another was replaced" do
    boot
    %w[default campaigns].each { visit "/send/#{it}" }
    wait_for("both sends") { notes.sort == ["start campaigns", "start default"] }

    # The worker for ordinary jobs dies. Only its own send hands over.
    visit "/kill/first-worker"
    wait_for("the send to start again") { notes.count("start default") == 2 }
    sleep 1
    assert_equal ["start campaigns"], notes.grep(/campaigns/)
    assert_equal 1, notes.count("hand-over default")

    # A real stop still reaches both, the replaced worker included.
    assert_operator stop, :<, 5
    assert_equal ["hand-over campaigns", "hand-over default", "hand-over default"], notes.grep(/hand-over/).sort
    assert_equal [[2]], queue("select count(*) from solid_queue_ready_executions")
    assert_empty queue("select id from solid_queue_failed_executions")
  end

  # Solid Queue isn't pinned. This is the reminder to look at the fix again.
  test "the stop fix is for this version of Solid Queue" do
    assert_equal "1.4.0", SolidQueue::VERSION,
      "Does this version stop its threads first (rails/solid_queue#845)? Then delete lib/solid_queue_stop_fix.rb. If not, run this file and change the version here."
  end

  test "the stop fix refuses a Solid Queue it doesn't fit" do
    script = %(require "solid_queue"; require "./lib/solid_queue_stop_fix"
      module SolidQueue; class AsyncSupervisor; def self.private_method_defined?(name) = name != :process_instances && super; end; end
      SolidQueueStopFix.apply!)
    out, status = Open3.capture2e(SETTINGS, "bin/rails", "runner", script, chdir: Rails.root.to_s)
    refute status.success?
    assert_includes out, "doesn't fit this version of Solid Queue: no process_instances"
  end

  private

  def boot
    @pid = Process.spawn(SETTINGS.merge("TEST_ENV_NUMBER" => @number, "PORT" => @port.to_s, "ONE_PROCESS_NOTES" => @notes),
      "bundle", "exec", "puma", "-C", "config/puma.rb", RACKUP, chdir: Rails.root.to_s, out: [log, "a"], err: [log, "a"])
    wait_for("Puma to start", 60) do
      Process.wait(@pid, Process::WNOHANG) && flunk(File.read(log).last(3000))
      queue("select count(*) from solid_queue_processes") == [[4]] && visit("/")
    end
  end

  def log = File.join(@dir, "log")

  def visit(path)
    Net::HTTP.get_response("127.0.0.1", path, @port).is_a?(Net::HTTPOK)
  rescue SystemCallError
    false
  end

  # Seconds it took.
  def stop
    started = now
    Process.kill(:TERM, @pid)
    wait_for_exit
    now - started
  end

  def wait_for_exit
    status = nil
    wait_for("Puma to exit") { (_, status = Process.wait2(@pid, Process::WNOHANG)) && status }
    @pid = nil
    status
  end

  def notes = File.readlines(@notes, chomp: true)

  def queue(sql)
    SQLite3::Database.new(@files["queue"], readonly: true) do |db|
      db.busy_timeout = 5000
      return db.execute(sql)
    end
  end

  def wait_for(what, seconds = 25)
    deadline = now + seconds
    until yield
      flunk "waited #{seconds}s for #{what}\n#{notes.last(5)}\n#{File.read(log).last(2000)}" if now > deadline
      sleep 0.1
    end
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
