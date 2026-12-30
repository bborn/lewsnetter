require "test_helper"
require "csv"
require "support/signup_forms"

# What a team can show about how somebody got on its list.
class SignupRecordsTest < ActionDispatch::IntegrationTest
  include SignupForms

  def join(email, **typed)
    sign_up(email, headers: {"HTTP_REFERER" => "https://blog.example/post?secret=1"}, **typed)
    confirm(last_signup, headers: {"REMOTE_ADDR" => "198.51.100.7"})
    last_signup
  end

  def rows
    post download_account_signup_form_url(@form)
    assert_response :ok
    CSV.parse(response.body.dup.force_encoding("UTF-8").delete_prefix("\uFEFF"), headers: true).map(&:to_h)
  end

  test "the subscriber's page shows what they agreed to, also after the form changed" do
    @form.update!(extra_fields: [{key: "city", label: "Which city?"}])
    signup = join("new@list.example", fields: {city: "Duluth"})
    @form.update!(headline: "Other words", consent_line: "Other consent")
    sign_in @user
    get account_subscriber_url(signup.subscriber)
    assert_select "[data-signup]", 1
    box = css_select("[data-signup]").text.squish
    ["Sunday notes", "on blog.example", "One good email every Sunday.", "Which city?", "Button: \"Sign up\"", "You'll get emails from", signup.ip, "confirmed from 198.51.100.7"].each { assert_includes box, it }
    ["Other words", "Other consent", "secret"].each { assert_not_includes box, it }

    get account_subscriber_url(@a)
    assert_select "[data-signup]", false
  end

  test "somebody who confirmed and then said they didn't ask for it is shown as that" do
    stopped = join("stopped@list.example")
    Signups::Refusal.new(stopped).call
    sign_in @user
    get account_subscriber_url(stopped.reload.subscriber)
    assert_includes css_select("[data-signup]").text, Signup::BLOCK_REASONS.fetch(Signups::Refusal::REASON)
  end

  test "somebody added without the confirmation email is shown as that" do
    @form.update_columns(confirmation_required: false)
    sign_up "new@list.example"
    sign_in @user
    get account_subscriber_url(last_signup.subscriber)
    assert_includes css_select("[data-signup]").text, "The form's confirmation email was off."
  end

  test "the file has everybody the form put on the list, and nobody who hasn't confirmed" do
    @form.update!(extra_fields: [{key: "city", label: "Which city?"}])
    first = join("new@list.example", first_name: "=1+1", fields: {city: "@Duluth"})
    sign_up "waiting@list.example"
    stopped = join("stopped@list.example")
    Signups::Refusal.new(stopped).call
    sign_in @user
    get edit_account_signup_form_url(@form)
    assert_select "button", "Download CSV"

    file = rows
    assert_equal %w[new@list.example stopped@list.example], file.pluck("email")
    assert_equal [["confirmed", "yes"], ["said they didn't ask for it", "no"]], file.map { it.values_at("status", "subscribed_now") }
    row = file.first
    assert_equal "'=1+1", row["first_name"], "a spreadsheet must not run it"
    assert_equal({"city" => "@Duluth"}, JSON.parse(row["answers"]))
    assert_equal ["blog.example", first.ip, "198.51.100.7", "One good email every Sunday.", "Sign up", "Which city?"],
      row.values_at("site", "ip_address", "confirmed_ip_address", "headline", "button", "questions")
    assert_equal first.reload.confirmed_at.utc.iso8601, row["confirmed_at"]
    assert_equal "no-store", response.headers["cache-control"]
    assert_match "#{@form.slug}-#{Date.current.iso8601}.csv", response.headers["content-disposition"]
  end

  test "only the team's admins get the file" do
    join "new@list.example"
    other = create(:onboarded_user)
    sign_in other
    post download_account_signup_form_url(@form)
    assert_response :not_found

    @team.memberships.create!(user: other, user_email: other.email, role_ids: [])
    # An error page forgets who is signed in.
    sign_in other
    post download_account_signup_form_url(@form)
    assert_not_equal 200, response.status
    assert_not_equal "text/csv", response.media_type
    assert_no_match "sign_in", response.location.to_s
    sign_in other
    get account_subscriber_url(last_signup.subscriber)
    assert_response :ok
    assert_select "[data-signup]", 1
    assert_not_includes response.body, last_signup.ip
  end

  test "a form nobody is on the list from has nothing to download" do
    sign_up "waiting@list.example"
    sign_in @user
    get edit_account_signup_form_url(@form)
    assert_no_match(/Download CSV/, response.body)
    assert_empty rows
  end
end
