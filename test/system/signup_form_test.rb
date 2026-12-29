require "application_system_test_case"
require "support/host_settings"
require "support/signup_forms"

# The whole way on a customer's host, in a browser: its policy could stop the
# style, the button, or the step to the owner's own page.
class SignupFormSystemTest < ApplicationSystemTestCase
  include SignupForms
  include HostSettings

  setup do
    set("CUSTOMER_DOMAIN" => "links.localhost")
    @server = Capybara::Server.new(app, port: nil).boot
  end
  # The next test would find this one's messages in the browser's log.
  teardown { page.driver.browser.logs.get(:browser) }

  test "from the form to the list, and on to the owner's page" do
    @form.update!(redirect_url: "https://shop.invalid/thanks", intro: "Garden notes.")
    host = URI(@form.url).host
    assert_equal "harbor-books.links.localhost", host

    travel_back
    visit "http://#{host}:#{@server.port}#{path}"
    assert_text "One good email every Sunday."
    assert_equal "rgb(31, 41, 55)", evaluate_script("getComputedStyle(document.querySelector('button')).backgroundColor")
    fill_in "First name", with: "Maya"
    fill_in "Email", with: "maya@list.example"
    sleep 3.1 # faster than a person is refused
    click_on "Sign up"
    assert_text "Check your email"

    visit "http://#{host}:#{@server.port}#{URI(html_of(@emails.sole)[%r{https?://[^"]+/confirm/[^"]+}]).path}"
    assert_text "Add maya@list.example to the list of Harbor Books?"
    assert_empty @team.subscribers.with_email("maya@list.example")
    click_on "Yes, add me"

    # Nothing answers there, so the browser shows its own error for the address.
    Timeout.timeout(15) { sleep 0.1 until page.current_url.start_with?("https://shop.invalid/thanks") || page.has_text?("shop.invalid", wait: 0) && page.has_no_text?("Continue to", wait: 0) }
    assert @team.subscribers.with_email("maya@list.example").sole.subscribed
  end
end
