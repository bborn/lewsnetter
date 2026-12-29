require "application_system_test_case"

# The layout loads Turbo, which ignores an answer to a form that isn't a
# redirect. Only a browser can say that the button isn't dead.
class UnsubscribeTest < ApplicationSystemTestCase
  setup do
    team = FactoryBot.create(:team, name: "Harbor Books")
    @subscriber = team.subscribers.create!(email: "reader@example.com", subscribed: true)
    @link = "/unsubscribe/#{@subscriber.to_sgid(for: "unsubscribe")}"
  end

  teardown { page.driver.browser.execute_cdp("Emulation.setScriptExecutionDisabled", value: false) }

  {"with" => false, "without" => true}.each do |with, disabled|
    test "the button unsubscribes #{with} JavaScript, and nothing presses it by itself" do
      visit @link
      if disabled
        page.driver.browser.execute_cdp("Emulation.setScriptExecutionDisabled", value: true)
        visit @link
      else
        assert page.evaluate_async_script("const done = arguments[0], wait = () => window.Turbo ? done(true) : setTimeout(wait, 50); wait()")
      end
      assert_text "Stop emails from Harbor Books?"
      sleep 1
      assert @subscriber.reload.subscribed

      click_on "Unsubscribe"
      assert_text "You've been unsubscribed."
      assert_not @subscriber.reload.subscribed
      assert_current_path @link
    end
  end
end
