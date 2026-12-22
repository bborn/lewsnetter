require "test_helper"

# Deeply nested Markdown must not take the whole Ruby process down. Each case
# runs in a forked child so a native stack overflow cannot kill the test runner.
class CommonmarkerNestingTest < ActiveSupport::TestCase
  NESTED = ("> " * 100_000) + "x"

  test "to_html survives deeply nested markdown" do
    assert_survives { Commonmarker.to_html(NESTED, options: {render: {unsafe: false}}) }
  end

  test "parse survives deeply nested markdown" do
    assert_survives { Commonmarker.parse(NESTED).to_html }
  end

  private

  def assert_survives
    pid = fork do
      yield
    rescue
      # A raised Ruby error is fine; only a dead process is a failure.
    ensure
      exit!(0)
    end
    _, status = Process.wait2(pid)
    assert status.exited? && status.success?, "process died: #{status.inspect}"
  end
end
