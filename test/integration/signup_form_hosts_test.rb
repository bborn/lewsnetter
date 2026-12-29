require "test_helper"
require "support/signup_forms"
require "support/host_settings"

# Which web address a team's forms answer on.
class SignupFormHostsTest < ActionDispatch::IntegrationTest
  include SignupForms
  include HostSettings

  setup { set("CUSTOMER_DOMAIN" => "links.example") }

  test "a form lives on the team's own host, and the app's host sends people there" do
    host = URI(@form.url).host
    assert_equal "harbor-books.links.example", host

    ask :get, path, host
    assert_response :ok
    ask :get, path, "post.acme.example"
    assert_redirected_to @form.url
    ask :get, "#{path}/style.css", host
    assert_response :ok
  end

  test "another team's host doesn't have it" do
    other = create(:team, name: "Lake Shop", signup_forms_enabled: true)
    host = UnsubscribeUrlHelper.host_for(team: other)
    assert_not_equal URI(@form.url).host, host
    signup = @form.signups.create!(team: @team, email: "a@list.example", state: "waiting", confirmation_sent_at: Time.current)
    [path, "#{path}/sent", "#{path}/welcome", "#{path}/style.css", "/confirm/#{signup.confirmation_token}", "/confirm/#{signup.confirmation_token}/stop"].each do |page|
      ask :get, page, host
      assert_response :not_found, page
    end
    [path, "/confirm/#{signup.confirmation_token}", "/confirm/#{signup.confirmation_token}/stop"].each do |page|
      ask :post, page, host
      assert_response :not_found, page
    end
    assert signup.reload.waiting?
    assert_empty @team.suppressions
  end

  test "the whole way on the team's host" do
    host = URI(@form.url).host
    ask :get, path, host
    stamp = css_select("input[name=stamp]").first["value"]
    travel 5.seconds
    process :post, path, params: {stamp: stamp, email: "new@list.example"}, headers: {"Host" => host, "HTTPS" => "on"}
    assert_redirected_to "#{@form.url}/sent"
    link = URI(html_of(@emails.sole)[%r{https?://[^"]+/confirm/[^"]+}])
    assert_equal host, link.host
    ask :post, link.path, host
    assert_response :see_other
    assert @team.subscribers.with_email("new@list.example").exists?
  end

  test "without a customer domain it's on the app's host" do
    set("CUSTOMER_DOMAIN" => nil)
    ask :get, path, "post.acme.example"
    assert_response :ok
  end
end
