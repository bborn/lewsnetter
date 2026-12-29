require "test_helper"

class EmailBlocksWorkerTest < ActiveSupport::TestCase
  DOC = {"v" => 1, "blocks" => []}.freeze

  def worker(**options) = EmailBlocks::Worker.new(**options).tap { |w| (@workers ||= []) << w }

  def fake(script, **options) = worker(command: ["node", "--input-type=module", "-e", script], **options)

  teardown { @workers&.each(&:stop) }

  test "answers, keeps the same process, and starts a new one when it dies" do
    w = worker
    assert_empty w.call(action: "validate", doc: DOC)["errors"]
    first = w.instance_variable_get(:@process).pid
    w.call(action: "validate", doc: DOC)
    assert_equal first, w.instance_variable_get(:@process).pid

    Process.kill("KILL", first)
    w.instance_variable_get(:@process).join
    assert_empty w.call(action: "validate", doc: DOC)["errors"]
    refute_equal first, w.instance_variable_get(:@process).pid
  end

  test "a hung or broken compiler raises instead of blocking a send" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(EmailBlocks::Worker::Unavailable) { fake("setInterval(() => {}, 1000)", start_timeout: 1).call(action: "validate", doc: DOC) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.9, "a hang was tried twice"
    assert_raises(EmailBlocks::Worker::Unavailable) { fake("console.log('nonsense'); setInterval(() => {}, 1000)").call(action: "validate", doc: DOC) }
  end

  test "Node quits when there's no work, and the next request starts another" do
    w = worker(idle: 0.3)
    3.times do
      assert_empty w.call(action: "validate", doc: DOC)["errors"]
      node = w.instance_variable_get(:@process)
      assert node.join(5), "still running"
    end
  end

  test "threads take turns and each gets its own answer" do
    w = worker
    answers = 8.times.map { |i| Thread.new { w.call(action: "validate", doc: {"v" => i, "blocks" => []})["errors"].size } }.map(&:value)
    assert_equal [1, 0, 1, 1, 1, 1, 1, 1], answers
  end

  # Ends a separate Ruby process that has used the compiler, and says whether
  # Node ended with it. With `fork`, a child of that process holds Node's input
  # open the whole time.
  def node_ends?(fork: false, &finish)
    script = <<~RUBY
      require "active_support/all"
      module Rails; def self.root = Pathname.new(#{Rails.root.to_s.dump}); end
      module Mjml; def self.mjml_binary = #{Mjml.mjml_binary.to_s.dump}; end
      module EmailBlocks; Error = Class.new(StandardError); end
      %w[fair_lock worker].each { |file| require Rails.root.join("app/services/email_blocks", file).to_s }
      EmailBlocks::Worker.instance.call(action: "validate", doc: {v: 1, blocks: []})
      node = EmailBlocks::Worker.instance.instance_variable_get(:@process).pid
      child = #{fork} ? fork { $stdout.reopen(File::NULL); sleep 30; exit!(0) } : 0
      puts "\#{node} \#{child}"
      $stdout.flush
      $stdin.gets
    RUBY
    Open3.popen2({"COVERAGE" => nil}, RbConfig.ruby, "-e", script, chdir: Rails.root.to_s) do |input, output, ruby|
      node, child = output.gets.split.map(&:to_i)
      assert running?(node)
      finish.call(input, ruby.pid)
      ruby.join(10) or flunk "Ruby didn't end"
      40.times { running?(node) ? sleep(0.1) : break }
      !running?(node)
    ensure
      [child, node].each { |pid| Process.kill("KILL", pid) if pid.to_i > 0 && running?(pid) }
    end
  end

  def running?(pid)
    File.exist?("/proc/#{pid}") ? !File.read("/proc/#{pid}/stat").match?(/\) Z /) : Process.kill(0, pid).present?
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end

  test "Node ends with Ruby, however Ruby ends" do
    [false, true].each do |fork|
      assert node_ends?(fork: fork) { |input, _| input.puts }, "normal exit, fork: #{fork}"
      assert node_ends?(fork: fork) { |_, pid| Process.kill("TERM", pid) }, "TERM, fork: #{fork}"
      assert node_ends?(fork: fork) { |_, pid| Process.kill("KILL", pid) }, "KILL, fork: #{fork}"
    end
  end

  test "the compiler doesn't get our environment" do
    ENV["EMAIL_BLOCKS_SECRET"] = "s"
    script = "import {createInterface} from 'node:readline'; for await (const l of createInterface({input: process.stdin})) process.stdout.write(JSON.stringify({id: JSON.parse(l).id, ok: true, seen: 'EMAIL_BLOCKS_SECRET' in process.env}) + '\\n')"
    refute fake(script).call(action: "x")["seen"]
  ensure
    ENV.delete("EMAIL_BLOCKS_SECRET")
  end

  # Answers with its own pid and what it was sent. "die" and "hang" do that.
  ECHO = <<~JS
    import {createInterface} from "node:readline"
    for await (const line of createInterface({input: process.stdin})) {
      const {id, say} = JSON.parse(line)
      if (say === "die") process.kill(process.pid, "SIGKILL")
      if (say === "hang") for (;;);
      await new Promise((done) => setTimeout(done, say === "slow" ? 300 : 0))
      process.stdout.write(JSON.stringify({id, ok: true, say, pid: process.pid}) + "\\n")
    }
  JS

  def assert_gone(pid)
    50.times { running?(pid) ? sleep(0.1) : break }
    refute running?(pid), "node #{pid} is still running"
  ensure
    Process.kill("KILL", pid) if running?(pid)
  end

  # What the block returned in a forked process.
  def in_fork
    reader, writer = IO.pipe(binmode: true)
    child = fork do
      reader.close
      writer.write(Marshal.dump(yield))
      writer.close
    rescue => e
      warn e.full_message
    ensure
      exit!
    end
    writer.close
    assert reader.wait_readable(15), "the forked process is stuck"
    Marshal.load(reader.read)
  ensure
    Process.kill("KILL", child)
    Process.wait(child)
  end

  test "dying or hanging mid-request fails that request and not the next" do
    w = fake(ECHO, timeout: 1)
    {"die" => EmailBlocks::Worker::Died, "hang" => EmailBlocks::Worker::TooSlow}.each do |trouble, error|
      pid = w.call(say: "a")["pid"]
      assert_raises(error) { w.call(say: trouble) }
      assert_gone pid
      assert_equal "b", w.call(say: "b")["say"]
    end
  end

  test "a request killed from outside is answered by a new process" do
    w = fake(ECHO)
    first = w.call(say: "a")["pid"]
    request = Thread.new { w.call(say: "slow") }
    sleep 0.1
    Process.kill("KILL", first)
    assert_equal "slow", request.value["say"]
    refute_equal first, request.value["pid"]
  end

  test "without node the error says so, and it works once node is there" do
    w = worker(command: ["no-such-node"])
    error = assert_raises(EmailBlocks::Worker::Unavailable) { w.call(say: "a") }
    assert_instance_of EmailBlocks::Worker::Unavailable, error
    assert_match "no-such-node", error.message
    w.instance_variable_set(:@command, ["node", "--input-type=module", "-e", ECHO])
    assert_equal "b", w.call(say: "b")["say"]
  end

  test "threads never get each other's answers, even after one is interrupted" do
    w = fake(ECHO)
    interrupted = Thread.new { w.call(say: "slow") }
    sleep 0.1
    interrupted.kill.join
    answers = 200.times.each_slice(25).map { |says| Thread.new { says.map { |i| [i, w.call(say: i)["say"]] } } }.flat_map(&:value)
    assert_equal 200, answers.size
    assert(answers.all? { |sent, got| sent == got })
  end

  test "a forked process starts its own, even when it forks mid-request" do
    w = fake(ECHO)
    parent = w.call(say: "a")["pid"]
    request = Thread.new { w.call(say: "slow") }
    sleep 0.1
    child = in_fork { w.call(say: "child") }
    assert_equal "child", child["say"]
    refute_equal parent, child["pid"]
    assert_equal ["slow", parent], request.value.values_at("say", "pid")
    assert_gone child["pid"]
  end

  test "a forked process that stops its worker leaves the parent's running" do
    w = fake(ECHO)
    parent = w.call(say: "a")["pid"]
    in_fork { w.stop }
    assert_equal parent, w.call(say: "b")["pid"]
  end

  test "an interrupted start is not used" do
    w = fake(ECHO)
    popen2 = Open3.method(:popen2)
    Open3.define_singleton_method(:popen2) do |*args, **options|
      popen2.call(*args, **options).tap { |stdin, *| stdin.define_singleton_method(:timeout=) { |_| raise Interrupt } }
    end
    assert_raises(Interrupt) { w.call(say: "a") }
    Open3.define_singleton_method(:popen2, popen2)
    assert_equal "b", w.call(say: "b")["say"]
  ensure
    Open3.define_singleton_method(:popen2, popen2)
  end

  test "a thread killed while it leaves the lock still lets the next one in" do
    lock = EmailBlocks::FairLock.new
    inner = lock.instance_variable_get(:@mutex)
    go = Queue.new
    leaving = Thread.new { lock.synchronize { go.pop } }
    sleep 0.05
    inner.lock
    go << true
    sleep 0.05
    leaving.kill
    sleep 0.05
    inner.unlock
    leaving.join
    following = Thread.new { lock.synchronize { :in } }
    assert following.join(3), "nobody can get the lock any more"
    assert_equal :in, following.value
  ensure
    following&.kill
  end

  test "a start that gets stuck is ended" do
    Tempfile.create("pid") do |file|
      w = fake("import fs from 'node:fs'; fs.writeFileSync(#{file.path.to_json}, String(process.pid)); setInterval(() => {}, 1000)", start_timeout: 1)
      # Not the email's fault, so not TooSlow or Died.
      assert_instance_of EmailBlocks::Worker::Unavailable, assert_raises(EmailBlocks::Error) { w.call(say: "a") }
      assert_gone Integer(file.read)
    end
  end

  test "a thread that keeps asking doesn't keep others waiting" do
    w = fake(ECHO)
    w.call(say: "a")
    turns = 0
    greedy = Thread.new { 2000.times { w.call(say: turns += 1) } }
    gone = Thread.new { 2000.times { w.call(say: "b") } }
    sleep 0.05
    gone.kill.join
    5.times do
      before = turns
      w.call(say: "c")
      assert_operator turns - before, :<, 20
    end
  ensure
    greedy.kill.join
  end

  test "replaces the process after a set number of requests" do
    w = fake(ECHO, max_requests: 3)
    pids = 7.times.map { w.call(say: "a")["pid"] }
    assert_equal [3, 3, 1], pids.tally.values
    assert_gone pids.first
  end

  # The real script, made to get stuck just after its first answer.
  test "node stops when Ruby is killed, even in the middle of a stuck compile" do
    stuck = File.read(EmailBlocks::Worker::SCRIPT).sub(/send\(JSON.*$/) { |answer| "#{answer}; setTimeout(() => { for (;;); }, 50)" }
    Tempfile.create(["worker", ".mjs"], File.dirname(EmailBlocks::Worker::SCRIPT)) do |script|
      script.write(stuck)
      script.flush
      pid = in_fork do
        w = worker(command: ["node", script.path, "unused"])
        w.call(action: "validate", doc: DOC)
        sleep 0.5
        w.instance_variable_get(:@process).pid
      end
      assert_gone pid
    end
  end
end
