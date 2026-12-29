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

  test "a subject that does too much work is shown as written" do
    subject = "{% for i in (1..9999999) %}{% endfor %}Hi"
    assert_equal subject, Campaign.new(subject: subject).display_subject
  end
end
