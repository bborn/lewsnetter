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
    assert_raises(EmailBlocks::Worker::Unavailable) { fake("setInterval(() => {}, 1000)", timeout: 1).call(action: "validate", doc: DOC) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.9, "a hang was tried twice"
    assert_raises(EmailBlocks::Worker::Unavailable) { fake("console.log('nonsense'); setInterval(() => {}, 1000)").call(action: "validate", doc: DOC) }
  end

  test "threads take turns and each gets its own answer" do
    w = worker
    answers = 8.times.map { |i| Thread.new { w.call(action: "validate", doc: {"v" => i, "blocks" => []})["errors"].size } }.map(&:value)
    assert_equal [1, 0, 1, 1, 1, 1, 1, 1], answers
  end

  test "the compiler doesn't get our environment" do
    ENV["EMAIL_BLOCKS_SECRET"] = "s"
    script = "import {createInterface} from 'node:readline'; for await (const l of createInterface({input: process.stdin})) process.stdout.write(JSON.stringify({id: JSON.parse(l).id, ok: true, seen: 'EMAIL_BLOCKS_SECRET' in process.env}) + '\\n')"
    refute fake(script).call(action: "x")["seen"]
  ensure
    ENV.delete("EMAIL_BLOCKS_SECRET")
  end
end
