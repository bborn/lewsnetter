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

  # The card is always white, so the app's dark mode must not reach it.
  test "every link and button can be read in dark mode, at rest and hovered" do
    FactoryBot.create(:sender_address, team: @subscriber.team, email: "news@example.com", verified: true)
    abuse = ENV["LEWSNETTER_ABUSE_EMAIL"]
    ENV["LEWSNETTER_ABUSE_EMAIL"] = "abuse@example.com"
    page.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [{name: "prefers-color-scheme", value: "dark"}])

    visit @link
    assert_text "Stop emails from"
    assert_readable
    click_on "Unsubscribe"
    assert_link "Re-subscribe"
    assert_readable
    visit "/unsubscribe/preview-only"
    assert_link "abuse@example.com"
    assert_readable
  ensure
    ENV["LEWSNETTER_ABUSE_EMAIL"] = abuse
    page.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [])
  end

  private

  def assert_readable
    page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>*{transition:none!important}</style>')")
    all("a, button").each do |element|
      assert_operator contrast(element), :>=, 4.5, element.text
      element.hover
      assert_operator contrast(element), :>=, 4.5, "#{element.text}, hovered"
    end
  end

  # Of the text with the nearest background behind it.
  def contrast(element)
    element.evaluate_script(<<~JS)
      (() => {
        const canvas = document.createElement("canvas").getContext("2d", { willReadFrequently: true })
        const rgba = color => {
          canvas.clearRect(0, 0, 1, 1)
          canvas.fillStyle = color
          canvas.fillRect(0, 0, 1, 1)
          return [...canvas.getImageData(0, 0, 1, 1).data]
        }
        const light = color => {
          const [r, g, b] = rgba(color).map(v => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)
          return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let behind = this
        while (behind.parentElement && !rgba(getComputedStyle(behind).backgroundColor)[3]) behind = behind.parentElement
        const pair = [light(getComputedStyle(this).color), light(getComputedStyle(behind).backgroundColor)].sort((a, b) => b - a)
        return (pair[0] + 0.05) / (pair[1] + 0.05)
      })()
    JS
  end
end
