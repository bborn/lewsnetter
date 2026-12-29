require "test_helper"

class EmailVerificationMailerTest < ActionMailer::TestCase
  test "the heading sits close to the paragraph under it" do
    mail = EmailVerificationMailer.verify(create(:onboarded_user)).deliver_now
    heading = Nokogiri::HTML(mail.html_part.decoded).at_css("h1")

    assert_match(/margin: 0 0 8px/, heading["style"])
    assert_equal "p", heading.next_element.name
  end
end
