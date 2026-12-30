require "application_system_test_case"

class WindowSizeTest < ApplicationSystemTestCase
  setup { skip "Selenium only" if use_cuprite? }

  # Whichever of these runs second finds the window as every test expects it.
  %w[one another].each do |name|
    test "#{name} test that makes the window small leaves it as it was" do
      visit new_user_session_path
      assert_equal WINDOW, page.driver.browser.manage.window.size.to_a
      page.current_window.resize_to(500, 700)
    end
  end
end
