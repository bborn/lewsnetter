require "application_system_test_case"
require "support/host_settings"

# The whole way on a customer's host: its policy could stop the page's button,
# and only a browser would show it. Chrome takes any *.localhost to this machine.
class CustomerHostUnsubscribeTest < ApplicationSystemTestCase
  include HostSettings

  setup { set("CUSTOMER_DOMAIN" => "links.localhost") }
  # What the page's policy blocked stays in the browser's log, where the next
  # test would find it.
  teardown { page.driver.browser.logs.get(:browser) }

  test "the button on a customer's host unsubscribes" do
    team = create(:team, name: "Harbor Books")
    subscriber = team.subscribers.create!(email: "reader@example.com", subscribed: true)
    link = URI(UnsubscribeUrlHelper.url_for(subscriber: subscriber))
    assert_equal "harbor-books.links.localhost", link.host
    server = Capybara::Server.new(app, port: nil).boot

    visit "http://#{link.host}:#{server.port}#{link.path}"
    assert_text "Stop emails from Harbor Books?"
    assert subscriber.reload.subscribed
    click_on "Unsubscribe"

    assert_text "You've been unsubscribed."
    assert_not subscriber.reload.subscribed
  end
end
