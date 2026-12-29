require "application_system_test_case"
require "support/signup_forms"

# The owner's setup page: its preview, fields and tags only work in a browser.
class SignupFormSetupTest < ApplicationSystemTestCase
  include SignupForms

  setup { travel_back }

  test "from a new form to a published one" do
    login_as(@user, scope: :user)
    visit account_team_signup_forms_path(@team)
    click_on "New form"
    fill_in "Name", with: "Guides"
    fill_in "Headline", with: "Free guides"
    click_on "Create form"

    within_frame(find("iframe[title=Preview]")) { assert_text "Free guides" }
    fill_in "Headline", with: "Better guides"
    within_frame(find("iframe[title=Preview]")) { assert_text "Better guides" }

    click_on "+ Add a question"
    find("input[aria-label=Question]").set("Which city?")
    within_frame(find("iframe[title=Preview]")) { assert_text "Which city?" }
    click_on "+ Add a question"
    within(all("ol > li").last) do
      find("input[aria-label=Question]").set("Topics")
      assert_no_selector "textarea"
      find("select[aria-label='Kind of answer']").select "Choose several"
      find("textarea").set("Roses\nTrees")
      check "Required"
      find("button[aria-label='Move this question up']").click
    end
    within_frame(find("iframe[title=Preview]")) { assert_text(/Topics.*Roses.*Trees.*Which city/m) }

    fill_in "Add these tags", with: "guides"
    find("#new_tag").send_keys(:enter)
    assert_text "guides"
    assert_equal "", find("#new_tag").value
    fill_in "Add these tags", with: "typed-only"

    click_on "Confirmation email"
    within_frame(find("iframe[title=Preview]")) { assert_text "One click to confirm" }
    find("label", text: "Send to a web page").click
    fill_in "Web page address", with: "https://shop.example/thanks"
    click_on "Publish form"
    assert_text "Your form is on the web."

    form = @team.signup_forms.order(:id).last
    assert form.published?
    assert_equal ["Better guides", %w[guides typed-only], "https://shop.example/thanks"], form.values_at(:headline, :tags, :redirect_url)
    assert_equal [{"key" => "topics", "label" => "Topics", "kind" => "choose_several", "required" => true, "choices" => %w[Roses Trees]}, {"key" => "which_city", "label" => "Which city?"}], form.extra_fields

    # Enter in a text box saves. It must not close the form.
    find("#signup_form_headline").send_keys(:enter)
    assert_text "Form saved."
    assert form.reload.published?

    click_on "Close form"
    within("#turbo-confirm") { click_on "Yes, continue" }
    assert_text "Your form is closed."
    assert_equal "closed", form.reload.status
  end

  test "turning the confirmation email off asks first" do
    login_as(@user, scope: :user)
    visit edit_account_signup_form_path(@form)
    find("button[value=confirmation_off]").click
    within("#turbo-confirm") { click_on "Cancel" }
    assert @form.reload.confirmation_required
    find("button[value=confirmation_off]").click
    within("#turbo-confirm") do
      assert_text "people can sign up somebody else"
      click_on "Yes, continue"
    end
    assert_text "The confirmation email is off."
    assert_not @form.reload.confirmation_required
    find("button[value=confirmation_on]").click
    assert_text "The confirmation email is on."
    assert @form.reload.confirmation_required
  end
end
