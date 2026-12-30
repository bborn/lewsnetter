require "test_helper"

class AILimitMailerTest < ActionMailer::TestCase
  test "says who used how much" do
    mail = AILimitMailer.reached(80, create(:team, name: "Acme"), "ops@example.com")
    assert_equal ["ops@example.com"], mail.to
    assert_equal "The team Acme used 80% of this month's AI", mail.subject
    assert_match "Nothing has stopped yet", mail.text_part.body.to_s
    assert_match "New AI requests have stopped", AILimitMailer.reached(100, nil, "ops@example.com").html_part.body.to_s
  end
end
