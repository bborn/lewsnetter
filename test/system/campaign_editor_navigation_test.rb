require "application_system_test_case"

# How the editor behaves with the browser's history and Turbo. Neither shows up
# outside a real browser.
class CampaignEditorNavigationTest < ApplicationSystemTestCase
  setup do
    user = FactoryBot.create(:onboarded_user)
    @team = user.current_team
    @campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Saved text",
      email_template: FactoryBot.create(:email_template, team: @team))
    login_as(user, scope: :user)
  end

  teardown { page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") }

  test "opening the editor adds one entry to the history, so one Back leaves it" do
    # Chrome keeps 50 pages per tab, and the tests before this one share theirs.
    switch_to_window open_new_window
    visit account_campaign_path(@campaign)
    entries = history_length
    click_on "Edit campaign"
    assert_preview "Saved text"
    assert_equal entries + 1, history_length

    # Neither does each update of the preview while someone types.
    type "First. "
    assert_preview "First. Saved text"
    type "Second. "
    assert_preview "Second. "
    assert_equal entries + 1, history_length

    page.go_back
    assert_current_path account_campaign_path(@campaign)
    assert_link "Edit campaign"
  end

  test "the preview still follows the text after Back and Forward" do
    visit account_campaign_path(@campaign)
    click_on "Edit campaign"
    assert_preview "Saved text"
    page.go_back
    assert_link "Edit campaign"
    page.go_forward
    assert_current_path edit_account_campaign_path(@campaign)
    assert_preview "Saved text"
    type "Back again. "
    assert_preview "Back again. Saved text"
    page.go_back
    assert_current_path account_campaign_path(@campaign)
  end

  [[1440, 900], [390, 844]].each do |width, height|
    test "a new campaign opens on Subject, in view, at #{width}x#{height}" do
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: height, deviceScaleFactor: 1, mobile: false)
      visit account_team_campaigns_path(@team)
      find("a[href='#{new_account_team_campaign_path(@team)}']", match: :first).click
      assert_subject_in_view height
      visit new_account_team_campaign_path(@team)
      assert_subject_in_view height

      # A save without a subject comes back with the error beside it.
      page.execute_script("document.querySelector('#campaign_subject').closest('form').noValidate = true")
      find(".campaign-edit-actions [type=submit]").click
      assert_text "Subject can't be blank."
      assert_subject_in_view height
    end
  end

  private

  def history_length = page.evaluate_script("history.length")

  # Read from outside the frame: its page is replaced on every update, and
  # within_frame fails if that happens while it looks.
  def assert_preview(text)
    shown = nil
    100.times do
      shown = page.evaluate_script("document.querySelector('#campaign_preview_frame')?.contentDocument?.body?.innerText") || ""
      break if shown.include?(text)
      sleep 0.1
    end
    assert_includes shown, text
  end

  def type(text)
    page.execute_script("const editor = document.querySelector('.CodeMirror').CodeMirror; editor.focus(); editor.setCursor(0, 0)")
    page.driver.browser.action.send_keys(text).perform
  end

  def assert_subject_in_view(height)
    assert_selector "#campaign_subject:focus"
    top, bottom = nil
    20.times do
      top, bottom = page.evaluate_script("(({top, bottom}) => [top, bottom])(document.querySelector('#campaign_subject').getBoundingClientRect())")
      break if top >= 0 && bottom <= height
      sleep 0.1
    end
    assert_operator top, :>=, 0, "Subject is above the window"
    assert_operator bottom, :<=, height, "Subject is below the window"
  end
end
