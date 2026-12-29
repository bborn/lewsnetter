require "application_system_test_case"
require "support/fake_dns"

class LinkHostProofSystemTest < ApplicationSystemTestCase
  include FakeDns

  test "copying the record with the keyboard, and checking" do
    Rails.cache.clear
    user = create(:onboarded_user)
    team = user.current_team
    login_as(user, scope: :user)
    visit account_team_email_sending_path(team)
    fill_in "Unsubscribe Host", with: "news.brand.example"
    click_on "Save"
    assert_text "One more step for news.brand.example"
    assert_equal "pending", evaluate_script("document.activeElement.dataset.linkHost"), "the panel is in view and read out"

    # What a page may write isn't the test's to read, so listen in.
    execute_script("window.copied = []; Object.defineProperty(navigator, 'clipboard', {value: {writeText: async (text) => { copied.push(text) }}})")
    ["Copy the name", "Copy the value"].each { |name| find("button[aria-label='#{name}']").send_keys(:enter) }
    assert_selector "[role=status]", text: "Copied", visible: :all, count: 2
    assert_equal ["_link-host.news.brand.example", LinkHostProof.record_value(team, "news.brand.example")], evaluate_script("copied")

    click_on "Check now"
    assert_text "We can't see the record yet."
    proof(team, "news.brand.example")
    click_on "Check now"
    assert_text "We found the record. Links in your emails now use news.brand.example."
    assert_equal "news.brand.example", team.ses_configuration.reload.unsubscribe_host
  end
end
