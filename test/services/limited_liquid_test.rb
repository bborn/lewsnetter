require "test_helper"

class LimitedLiquidTest < ActiveSupport::TestCase
  def render(source, variables = {}) = LimitedLiquid.render(Liquid::Template.parse(source, error_mode: :lax), variables)

  test "ordinary templates render as Liquid renders them" do
    [
      ["{% for t in tags %}{{ t | upcase }} {% endfor %}", {"tags" => %w[a b]}],
      ["{% for i in (1..n) %}{{ i }}{% endfor %}", {"n" => 5}],
      ["{{ (1..3) | join: ', ' }}{% cycle 'a', 'b' %}{{ 2 | times: 3 }}", {}],
      ["{{ text | replace: 'a', 'b' | append: '!' }}{{ missing | default: 'x' }}", {"text" => "banana"}]
    ].each { |source, variables| assert_equal Liquid::Template.parse(source).render(variables), render(source, variables) }
  end

  # 100 KB kept, a tenth of what MAX_ASSIGNED_BYTES allows.
  test "a loop that captures a few kilobytes each time renders" do
    text = "{% for i in (1..20) %}{% capture card %}{{ i }}:#{"x" * 5_000};{% endcapture %}{{ card }}{% endfor %}"
    output = LimitedLiquid.render(Liquid::Template.parse(text))
    assert_equal (1..20).map { |i| "#{i}:#{"x" * 5_000};" }.join, output
  end

  test "too much work raises instead of returning Liquid's error text" do
    assert_raises(LimitedLiquid::TooMuchWork) { render("{% for i in (1..n) %}{{ i }}{% endfor %}", {"n" => 200_000}) }
  end

  # Each stops in well under 0.1s of CPU time. Without the size check before
  # replace and join, those build a 10 GB string first and take about 2s.
  test "work that would hold up a worker stops quickly" do
    text = {"s" => "x" * 100_000}
    [
      ["{% for i in (1..n) %}{% endfor %}", {"n" => 3_000_000}],
      ["{% for i in (1..n) %}{% endfor %}", {"n" => "99999999999999"}],
      ["{% for i in (1..99999999999999) limit: 3 %}{{ i }}{% endfor %}", {}],
      ["{% tablerow i in (1..n) %}{% endtablerow %}", {"n" => 3_000_000}],
      ["{% for i in (1..1000) %}{% for j in (1..1000) %}{% endfor %}{% endfor %}", {}],
      ["{% assign a = s | split: '' %}{% for i in a %}{% for j in a %}{% endfor %}{% endfor %}", {"s" => "x" * 90_000}],
      ["{% assign a = 'xxxxxxxxxx' %}{% for i in (1..40) %}{% assign a = a | append: a %}{% endfor %}", {}],
      ["{% assign n = 9 %}{% for i in (1..60) %}{% assign n = n | times: n %}{% endfor %}", {}],
      ["{{ s | replace: 'x', s }}", text], ["{{ s | replace: '', s }}", text],
      ["{{ s | split: '' | join: s }}", text], ["{{ (1..9999999) | join: '' }}", {}]
    ].each do |source, variables|
      started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      assert_raises(LimitedLiquid::TooMuchWork, source) { render(source, variables) }
      assert_operator Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started, :<, 0.5, source
    end
  end

  test "a subject that does too much work is shown as written" do
    subject = "{% for i in (1..9999999) %}{% endfor %}Hi"
    assert_equal subject, Campaign.new(subject: subject).display_subject
  end
end
