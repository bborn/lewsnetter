require "test_helper"

class EmailBlocksCompilerTest < ActiveSupport::TestCase
  # Says which process answered. "slow" takes longer than the shared one gets.
  SCRIPT = <<~JS
    import {createInterface} from "node:readline"
    for await (const line of createInterface({input: process.stdin})) {
      const {id, say} = JSON.parse(line)
      if (say === "stuck") for (;;);
      if (say === "slow") await new Promise((done) => setTimeout(done, 1200))
      process.stdout.write(JSON.stringify({id, ok: true, say, pid: process.pid}) + "\\n")
    }
  JS

  setup do
    command = ["node", "--input-type=module", "-e", SCRIPT]
    @shared = EmailBlocks::Worker.new(command: command, timeout: 0.7)
    @real_new = EmailBlocks::Worker.method(:new)
    @real_instance = EmailBlocks::Worker.instance
    EmailBlocks::Worker.instance_variable_set(:@instance, @shared)
    @alone = alone = []
    real_new = @real_new
    EmailBlocks::Worker.define_singleton_method(:new) { |**| real_new.call(command: command, timeout: 3).tap { |w| alone << w } }
    # What counts as slow for the emails here.
    @timeout = EmailBlocks::Worker::TIMEOUT
    timeout_is 1
    forget
  end

  teardown do
    @shared.stop
    EmailBlocks::Worker.singleton_class.remove_method(:new)
    EmailBlocks::Worker.instance_variable_set(:@instance, @real_instance)
    timeout_is @timeout
    forget
  end

  def timeout_is(value)
    EmailBlocks::Worker.send(:remove_const, :TIMEOUT)
    EmailBlocks::Worker.const_set(:TIMEOUT, value)
  end

  def slow = EmailBlocks::Compiler.instance_variable_get(:@slow)

  def forget = slow.clear

  def compile(say, source: say) = EmailBlocks::Compiler.call({say: say}, source: source)

  test "quick emails share one process" do
    assert_equal 1, 3.times.map { compile("quick")["pid"] }.uniq.size
    assert_empty @alone
  end

  test "a slow email gets its own process, and its campaign goes straight there afterwards" do
    assert_equal "slow", compile("slow", source: "campaign")["say"]
    shared = compile("quick", source: "other")["pid"]
    assert_equal "slow", compile("slow", source: "campaign")["say"]
    assert_equal shared, compile("quick", source: "other")["pid"], "the shared process was asked again"
    assert_equal 2, @alone.size
    assert(@alone.none? { |w| w.send(:running?) }, "left running")

    slow.transform_values! { |time| time - EmailBlocks::Compiler::REMEMBER_FOR }
    compile("quick", source: "campaign")
    assert_equal 2, @alone.size, "not forgotten after an hour"
  end

  test "a quick email that was held up by a busy machine isn't remembered as slow" do
    @shared.define_singleton_method(:call) { |_| raise EmailBlocks::Worker::Unavailable, "busy" }
    timeout_is 5
    assert_equal "quick", compile("quick")["say"]
    assert_empty slow
  end

  test "starting Node doesn't count as the email being slow" do
    @shared.define_singleton_method(:call) { |_| raise EmailBlocks::Worker::TooSlow }
    start = EmailBlocks::Worker.instance_method(:start)
    EmailBlocks::Worker.define_method(:start) { start.bind_call(self).tap { sleep 1.1 } }
    assert_equal "quick", compile("quick")["say"]
    assert_empty slow
  ensure
    EmailBlocks::Worker.define_method(:start, start)
    EmailBlocks::Worker.send(:private, :start)
  end

  test "it is too slow only when its own process can't do it either" do
    assert_raises(EmailBlocks::Worker::TooSlow) { compile("stuck") }
    assert_equal [1, 1], [@alone.size, slow.size]
    assert(@alone.none? { |w| w.send(:running?) }, "left running")
  end

  test "remembers only so many" do
    600.times { |i| EmailBlocks::Compiler.send(:remember, i, true) }
    assert_equal EmailBlocks::Compiler::MAX_REMEMBERED, slow.size
    assert EmailBlocks::Compiler.send(:slow?, 599)
    refute EmailBlocks::Compiler.send(:slow?, 0)
  end

  test "a slow email doesn't hold up the others" do
    compile("slow", source: "campaign")
    compile("quick")
    busy = Thread.new { 2.times { compile("slow", source: "campaign") } }
    longest = 100.times.map do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      compile("quick")
      sleep 0.005
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end.max
    assert busy.alive?
    assert_operator longest, :<, 0.7
  ensure
    busy&.join
  end
end
