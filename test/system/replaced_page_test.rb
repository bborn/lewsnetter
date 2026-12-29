require "application_system_test_case"

# Chrome can't be made to do this on demand, so its answer is put in between.
class ReplacedPageTest < ApplicationSystemTestCase
  GONE = %(unknown error: unhandled inspector error: {"code":-32000,"message":"Node with given id does not belong to the document"})

  setup { skip "Selenium only" if use_cuprite? }

  # The next command to Chrome gets this error, the ones after it a real answer.
  def next_answer(message)
    http = page.driver.browser.send(:bridge).http
    http.define_singleton_method(:call) do |*|
      singleton_class.remove_method(:call)
      raise Selenium::WebDriver::Error::UnknownError, message
    end
  end

  test "a page that replaced itself while it was read is read again" do
    visit new_user_session_path
    next_answer GONE
    assert_field "Email"
    next_answer GONE
    assert_no_text "Not on this page"
  end

  test "any other unknown error from Chrome still fails the test" do
    visit new_user_session_path
    next_answer "unknown error: something else"
    assert_raises(Selenium::WebDriver::Error::UnknownError) { assert_field "Email" }
  end
end
