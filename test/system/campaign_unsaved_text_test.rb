require "application_system_test_case"

# The campaign editor keeps unsaved text in the browser tab and gives it back.
class CampaignUnsavedTextTest < ApplicationSystemTestCase
  KEPT = "Unsaved changes restored."
  SAVED_ELSEWHERE = "This campaign was saved somewhere else while you were editing."

  setup do
    # The form's dates are in the person's time zone, as it says beside the
    # field. A browser somewhere else must not move them.
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Chicago")
    @user = FactoryBot.create(:onboarded_user, time_zone: "Tokyo")
    @team = @user.current_team
    @template = FactoryBot.create(:email_template, team: @team)
    @other_template = FactoryBot.create(:email_template, team: @team, name: "Second template")
    @segment = FactoryBot.create(:segment, team: @team, name: "Book club")
    @sender = FactoryBot.create(:sender_address, team: @team, verified: true)
    @campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Saved text", email_template: @template)
    login_as(@user, scope: :user)
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
    page.driver.browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: @script) if @script
  end

  test "Back and Forward bring back every field, and the preview" do
    open_editor
    fill_everything
    page.go_back
    assert_link "Edit campaign"
    page.go_forward
    assert_text KEPT
    assert_everything_filled
    assert_preview "Typed text"

    # It only fills the form. The campaign is as it was.
    @campaign.reload
    assert_equal ["Winter reading list", "Saved text", nil, "draft"], [@campaign.subject, @campaign.body_markdown, @campaign.scheduled_for, @campaign.status]

    save
    @campaign.reload
    assert_equal Time.utc(2031, 3, 4, 0, 30), @campaign.scheduled_for
    assert_equal ["Typed subject", "draft"], [@campaign.subject, @campaign.status]
  end

  test "following a link away and coming back keeps the text" do
    open_editor
    type_body "Typed text. "
    click_on "Campaign overview"
    click_on "Edit campaign"
    assert_text KEPT
    assert_body "Typed text. Saved text"
  end

  test "a reload keeps the text" do
    open_editor
    type_body "Typed text. "
    page.refresh
    assert_text KEPT
    assert_body "Typed text. Saved text"
    assert_preview "Typed text. Saved text"
  end

  test "a new campaign keeps its text until it is saved" do
    visit new_account_team_campaign_path(@team)
    fill_everything
    visit account_team_campaigns_path(@team)
    visit new_account_team_campaign_path(@team)
    assert_text KEPT
    assert_everything_filled
    save
    assert_equal "Typed subject", @team.campaigns.order(:id).last.subject
    visit new_account_team_campaign_path(@team)
    assert_untouched ""
  end

  test "a save drops the kept text" do
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    save
    assert_nothing_kept
    # Even if the campaign goes back to what it was.
    @campaign.reload.update!(subject: "Winter reading list")
    visit edit_account_campaign_path(@campaign)
    assert_untouched "Winter reading list"
  end

  test "a failed save shows what the server returned and keeps it" do
    open_editor
    fill_in "campaign_subject", with: ""
    page.execute_script("document.querySelector('#campaign_subject').closest('form').noValidate = true")
    type_body "Typed text. "
    find(".campaign-edit-actions [type=submit]").click
    assert_text "Subject can't be blank."
    assert_no_text KEPT
    assert_body "Typed text. Saved text"
    click_on "Campaign overview"
    click_on "Edit campaign"
    assert_text KEPT
    assert_field "campaign_subject", with: ""
    assert_body "Typed text. Saved text"
  end

  test "Discard goes back to the saved version" do
    open_editor
    fill_everything
    page.refresh
    assert_text KEPT
    click_on "Discard"
    assert_untouched "Winter reading list"
    assert_body "Saved text"
    assert_field "campaign_scheduled_for", with: ""
    assert_preview "Saved text", without: "Typed text"
    assert_nothing_kept
    page.refresh
    assert_untouched "Winter reading list"
  end

  test "typing back to the saved text leaves nothing to keep" do
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    assert_kept "Typed subject"
    fill_in "campaign_subject", with: "Winter reading list"
    assert_nothing_kept
  end

  test "a campaign saved somewhere else is shown, and the kept text is offered" do
    open_editor
    type_body "Typed text. "
    @campaign.update!(body_markdown: "Text from a teammate", preheader: "Preheader from a teammate")
    page.refresh
    assert_text SAVED_ELSEWHERE
    assert_no_text KEPT
    assert_body "Text from a teammate"
    assert_preview "Text from a teammate"

    # Typing now doesn't replace what is on offer.
    fill_in "campaign_subject", with: "Typed later"
    page.refresh
    assert_text SAVED_ELSEWHERE
    assert_text KEPT
    assert_field "campaign_subject", with: "Typed later"

    click_on "Use my text"
    assert_no_text SAVED_ELSEWHERE
    assert_body "Typed text. Saved text"
    # Only what this person changed comes back.
    assert_field "campaign_preheader", with: "Preheader from a teammate"
    page.refresh
    assert_text KEPT
    assert_no_text SAVED_ELSEWHERE
    assert_body "Typed text. Saved text"
    assert_equal "Text from a teammate", @campaign.reload.body_markdown
  end

  test "the kept text can be turned down after a save somewhere else" do
    open_editor
    type_body "Typed text. "
    @campaign.update!(body_markdown: "Text from a teammate")
    page.refresh
    click_on "Discard my text"
    assert_no_text SAVED_ELSEWHERE
    assert_body "Text from a teammate"
    assert_nothing_kept
  end

  test "a kept date that has passed comes back as it was, and is refused" do
    open_editor
    set_date "2020-01-02T03:04"
    page.refresh
    assert_text KEPT
    assert_field "campaign_scheduled_for", with: "2020-01-02T03:04"
    click_on "Update Campaign"
    assert_text "Scheduled for has already passed."
    assert_field "campaign_scheduled_for", with: "2020-01-02T03:04"
    assert_equal ["draft", nil], [@campaign.reload.status, @campaign.scheduled_for]
  end

  test "a date that was changed but not saved comes back, and moves a scheduled campaign once saved" do
    sendable
    at = Time.utc(2031, 3, 1, 0, 0)
    @campaign.update!(scheduled_for: at)
    open_editor
    assert_field "campaign_scheduled_for", with: "2031-03-01T09:00"
    set_date "2031-03-04T09:30"
    click_on "Campaign overview"
    # It schedules what was saved. The unsaved text can still be saved later.
    confirm { click_on "Schedule for Mar 1, 2031, 9:00 AM" }
    assert_text "Scheduled for Mar 1, 2031, 9:00 AM, Tokyo."
    assert_equal ["scheduled", at], [@campaign.reload.status, @campaign.scheduled_for]
    click_on "Edit campaign"
    assert_text KEPT
    assert_field "campaign_scheduled_for", with: "2031-03-04T09:30"
    save
    assert_equal ["scheduled", Time.utc(2031, 3, 4, 0, 30)], [@campaign.reload.status, @campaign.scheduled_for]
  end

  test "someone else on the same tab doesn't get the text" do
    other = FactoryBot.create(:onboarded_user, first_name: "Other")
    @team.memberships.create!(user: other, user_email: other.email, role_ids: [Role.admin.id])
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    assert_kept "Typed subject"
    login_as(other, scope: :user)
    page.refresh
    assert_untouched "Winter reading list"
    assert_nothing_kept
  end

  test "signing out drops the text" do
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    assert_kept "Typed subject"
    page.execute_script("document.querySelector('form[action$=\"/sign_out\"]').requestSubmit()")
    assert_no_selector "#campaign_subject"
    assert_nothing_kept
  end

  test "a refused send doesn't drop the text" do
    sendable
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    click_on "Campaign overview"
    assert_button "Send to 1 subscriber"
    # Without a callback, or the page would take the button away.
    @campaign.update_columns(sender_address_id: nil)
    confirm { click_on "Send to 1 subscriber" }
    assert_text "Not sent."
    assert_kept "Typed subject"
  end

  test "a send that is still in line can be undone, so the text goes once it starts" do
    sendable
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    click_on "Campaign overview"
    # In line, as when no worker has got to it yet.
    adapter = SendCampaignJob.queue_adapter
    SendCampaignJob.queue_adapter = ActiveJob::QueueAdapters::TestAdapter.new
    confirm { click_on "Send to 1 subscriber" }
    assert_text "Campaign queued for sending."
    assert_kept "Typed subject"
    click_on "Back to draft"
    assert_text "The campaign is a draft again"
    click_on "Edit campaign"
    assert_text KEPT
    assert_field "campaign_subject", with: "Typed subject"

    # Now the job runs, with a stand-in for Amazon.
    SendCampaignJob.queue_adapter = adapter
    click_on "Campaign overview"
    confirm { click_on "Send to 1 subscriber" }
    assert_text "Campaign queued for sending."
    assert_equal "sent", @campaign.reload.status
    assert_nothing_kept
  ensure
    SendCampaignJob.queue_adapter = adapter if adapter
  end

  test "deleting the campaign drops the text" do
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    click_on "Campaign overview"
    assert_link "Edit campaign"
    assert_kept "Typed subject"
    confirm { find(".campaign-show-footer__danger").click }
    assert_current_path account_team_campaigns_path(@team)
    assert_nothing_kept
  end

  test "a campaign that went out in the meantime drops the text" do
    open_editor
    fill_in "campaign_subject", with: "Typed subject"
    @campaign.update_columns(status: "sent", sent_at: Time.current)
    page.refresh
    assert_untouched "Winter reading list"
    assert_nothing_kept
  end

  # It is written in its own editor, which saves by itself.
  test "an email made of blocks isn't kept here" do
    @campaign.update_columns(body_blocks: {"version" => 1, "blocks" => []})
    visit account_campaign_path(@campaign)
    click_on "Audience and sender"
    assert_current_path edit_account_campaign_path(@campaign)
    assert_no_field "campaign_subject"
    assert_no_selector "[data-controller~='unsaved-campaign']"
    assert_nothing_kept
  end

  test "the editor works when the browser blocks storage" do
    @script = page.driver.browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)
      // Stimulus reports a controller's error here and carries on.
      window.reported = []
      window.onerror = message => { window.reported.push(message) }
      Object.defineProperty(window, "sessionStorage", { get() { throw new DOMException("Blocked", "SecurityError") } })
    JS
    @script = @script["identifier"]
    open_editor
    type_body "Typed text. "
    assert_preview "Typed text. Saved text"
    fill_in "campaign_subject", with: "Typed subject"
    assert_empty page.evaluate_script("window.reported")
    save
    assert_equal ["Typed subject", "Typed text. Saved text"], @campaign.reload.values_at(:subject, :body_markdown)
  end

  test "text that no longer fits in storage isn't given back half done" do
    open_editor
    fill_in "campaign_subject", with: "Typed"
    assert_kept "Typed"
    page.execute_script("Storage.prototype.setItem = () => { throw new DOMException('Full', 'QuotaExceededError') }")
    fill_in "campaign_subject", with: "Typed subject"
    assert_nothing_kept
    click_on "Campaign overview"
    click_on "Edit campaign"
    assert_untouched "Winter reading list"
  end

  private

  def sendable
    @team.subscribers.create!(email: "reader@example.com", external_id: "reader", subscribed: true)
    @template.update!(mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{body}}#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>")
    @campaign.update!(sender_address: @sender)
  end

  def open_editor
    visit account_campaign_path(@campaign)
    click_on "Edit campaign"
    assert_selector ".CodeMirror"
  end

  def fill_everything
    fill_in "campaign_subject", with: "Typed subject"
    fill_in "campaign_preheader", with: "<b>Typed</b> preheader"
    type_body "Typed text. "
    find(".campaign-edit-disclosure summary").click
    fill_in "campaign_body_mjml", with: "<mjml><mj-body><mj-section><mj-column><mj-text>Typed text</mj-text></mj-column></mj-section></mj-body></mjml>"
    select "Second template", from: "campaign_delivery_format"
    select "Book club", from: "campaign_segment_id"
    find("#campaign_sender_address_id option[value='#{@sender.id}']").select_option
    set_date "2031-03-04T09:30"
  end

  def assert_everything_filled
    assert_field "campaign_subject", with: "Typed subject"
    assert_field "campaign_preheader", with: "<b>Typed</b> preheader"
    assert_match(/\ATyped text\. /, body)
    assert_includes find("#campaign_body_mjml", visible: :all).value, "<mj-text>Typed text</mj-text>"
    assert_field "campaign_delivery_format", with: @other_template.id.to_s
    assert_field "campaign_segment_id", with: @segment.id.to_s
    assert_field "campaign_sender_address_id", with: @sender.id.to_s
    assert_field "campaign_scheduled_for", with: "2031-03-04T09:30"
  end

  def set_date(value)
    page.execute_script("const f = document.querySelector('#campaign_scheduled_for'); f.value = '#{value}'; f.dispatchEvent(new Event('input', {bubbles: true}))")
  end

  def type_body(text)
    assert_selector ".CodeMirror"
    page.execute_script("const editor = document.querySelector('.CodeMirror').CodeMirror; editor.focus(); editor.setCursor(0, 0)")
    page.driver.browser.action.send_keys(text).perform
    assert_match(/\A#{Regexp.escape(text)}/, body)
  end

  def confirm
    yield
    find("#turbo-confirm button[value=confirm]").click
  end

  def save
    find(".campaign-edit-actions [type=submit]").click
    assert_link "Edit campaign"
  end

  # In the editor people see, not only the field behind it.
  def body
    assert_selector ".CodeMirror"
    page.evaluate_script("document.querySelector('.CodeMirror').CodeMirror.getValue()")
  end

  def assert_body(text) = assert_equal(text, body)

  def assert_untouched(subject)
    assert_selector ".CodeMirror"
    assert_no_text KEPT
    assert_no_text SAVED_ELSEWHERE
    assert_field "campaign_subject", with: subject
  end

  def kept
    page.evaluate_script("Object.keys(sessionStorage).filter(key => key.startsWith('unsaved-campaign:')).map(key => sessionStorage[key]).join()")
  end

  def assert_kept(text) = assert_includes(kept, text)

  def assert_nothing_kept
    20.times { kept.empty? ? break : sleep(0.1) }
    assert_empty kept
  end

  def assert_preview(text, without: nil)
    shown = nil
    100.times do
      shown = page.evaluate_script("document.querySelector('#campaign_preview_frame')?.contentDocument?.body?.innerText") || ""
      break if shown.include?(text) && !(without && shown.include?(without))
      sleep 0.1
    end
    assert_includes shown, text
    refute_includes shown, without if without
  end
end
