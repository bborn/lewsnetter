require "support/scripted_agent"

# Runs the agent's replies in processes of their own, which can be stopped in
# the middle. The tests can't use a transaction, because other processes don't
# see what is in it, so what they made is removed afterwards.
module ReplyWorkers
  # Where a worker can be told to wait, so it can be stopped there.
  POINTS = {
    asked: [RubyLLM::Provider, :complete, :before],
    words: [Chats::Events, :words, :after],
    called: [Mcp::Tool::Base, :invoke, :before],
    changed: [Mcp::Tool::Base, :invoke, :after],
    answered: [RubyLLM::ActiveRecord::ChatMethods, :run_tools, :before]
  }.freeze

  def self.included(base)
    base.use_transactional_tests = false
    # Before ScriptedAgent's setup, so the rows it makes are removed too.
    base.setup do
      @had = tables.index_with { |table| db.select_value("SELECT MAX(rowid) FROM #{table}").to_i }
      @folder = Pathname(Dir.mktmpdir)
      @workers = []
      log = @log = @folder.join("events")
      @original_broadcast = ChatChannel.method(:broadcast_to)
      ChatChannel.define_singleton_method(:broadcast_to) { |_, payload| File.write(log, "#{payload.merge(pid: Process.pid).to_json}\n", mode: "a") }
    end
    base.teardown do
      @workers.each do |worker|
        Process.kill(:KILL, worker)
        Process.wait(worker)
      rescue Errno::ESRCH, Errno::ECHILD
        # It ended by itself.
      end
      ChatChannel.singleton_class.remove_method(:broadcast_to)
      @folder.rmtree
      db.disable_referential_integrity { @had.each { |table, last| db.execute("DELETE FROM #{table} WHERE rowid > #{last}") } }
    end
    base.include ScriptedAgent
  end

  # Starts a worker on the reply. With `at`, returns once it waits at that point.
  def worker(reply, at: nil, start: nil)
    seen, tell = IO.pipe
    @workers << fork do
      seen.close
      wait_for(start) if start
      halt_at(at, tell) if at
      result = Chats::Runner.new(ChatReply.find(reply.id)).call
      File.write(@folder.join("result-#{Process.pid}"), result)
    rescue Exception => error # standard:disable Lint/RescueException
      File.write(@folder.join("result-#{Process.pid}"), "#{error.class}: #{error.message}\n#{error.backtrace.first(9).join("\n")}")
    ensure
      exit!(0)
    end
    tell.close
    pid = @workers.last
    return pid unless at

    flunk "the worker didn't get to #{at}: #{result_of(pid)}" unless seen.wait_readable(20) && seen.gets
    pid
  end

  # The pipe's writing end is open here too, and closes with the parent's.
  def wait_for(pipe)
    pipe.last.close
    pipe.first.read
  end

  # Lets everything that waits for this pipe go at once.
  def let_go(pipe) = pipe.each(&:close)

  def halt_at(point, tell)
    owner, name, time = POINTS.fetch(point)
    halted = false
    halt = lambda do
      next if halted
      halted = true
      tell.puts "here"
      sleep 0.02 until @folder.join("go-#{Process.pid}").exist?
    end
    owner.prepend(Module.new do
      define_method(name) do |*args, **options, &block|
        halt.call if time == :before
        super(*args, **options, &block).tap { halt.call if time == :after }
      end
    end)
  end

  def result_of(pid)
    Timeout.timeout(20) { Process.wait(pid) }
    @folder.join("result-#{pid}").then { |file| file.read if file.exist? }
  end

  def kill(pid)
    Process.kill(:KILL, pid)
    Process.wait(pid)
  end

  # Stops a worker where it is, and lets it go on later.
  def freeze_worker(pid) = Process.kill(:STOP, pid)

  def thaw(pid)
    FileUtils.touch(@folder.join("go-#{pid}"))
    Process.kill(:CONT, pid)
  end

  # What a minute without a sign of life leaves in the database.
  def a_minute_passes
    past = 5.seconds.ago
    Chat.where.not(claim_token: nil).update_all(claimed_until: past)
    RubyLLM::ActiveRecord::ToolCall.where.not(claimed_until: nil).update_all(claimed_until: past)
    ChatReply.update_all(claimed_at: 2.minutes.ago, updated_at: 2.minutes.ago)
  end

  # The check that runs every minute, and the job it makes.
  def the_check_runs
    a_minute_passes
    UnfinishedRepliesJob.perform_now
  end

  def events(pid: nil)
    return [] unless @log.exist?
    @log.readlines.map { |line| JSON.parse(line) }.select { |event| pid.nil? || event["pid"] == pid }
  end

  def db = ActiveRecord::Base.connection

  def tables = db.tables - %w[schema_migrations ar_internal_metadata]
end
