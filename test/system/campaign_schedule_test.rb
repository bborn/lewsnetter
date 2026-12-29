require "application_system_test_case"
require "support/fake_ses"

# Scheduling from the page: what the buttons ask first, and which clock the
# date field uses. The browser is in Chicago throughout, and the person isn't.
class CampaignScheduleSystemTest < ApplicationSystemTestCase
  include FakeSes

  setup do
    ses
    @user.update!(time_zone: "Tokyo")
    login_as(@user, scope: :user)
    cdp "Emulation.setTimezoneOverride", timezoneId: "America/Chicago"
    # 9:00 AM in Tokyo, some days from now.
    @at = 5.days.from_now.utc.midnight
    @label = PersonTime.new(user: @user, team: nil).long(@at)
  end

  teardown do
    cdp "Emulation.setTimezoneOverride", timezoneId: ""
    cdp "Emulation.clearDeviceMetricsOverride"
  end

  test "a date typed in the form can be scheduled, unscheduled and scheduled again" do
    c = campaign
    visit edit_account_campaign_path(c)
    pick @at.strftime("%Y-%m-%dT09:00")
    assert_text "After you save, press Schedule on the campaign's page. Times are in Tokyo, your time zone."
    click_on "Update Campaign"
    assert_text "Nothing goes out until you press Schedule."
    assert_equal ["draft", @at], c.reload.values_at(:status, :scheduled_for)

    click_on "Schedule for #{@label}"
    asked = "This campaign goes out on #{@label}, Tokyo, to 3 subscribers as of now. Schedule it?"
    answer "cancel", asked
    assert_equal "draft", c.reload.status
    click_on "Schedule for #{@label}"
    answer "confirm", asked
    assert_text "Scheduled for #{@label}, Tokyo."
    assert_equal ["scheduled", @at], c.reload.values_at(:status, :scheduled_for)

    visit edit_account_campaign_path(c)
    assert_field "Scheduled for", with: @at.strftime("%Y-%m-%dT09:00")
    visit account_campaign_path(c)
    click_on "Unschedule"
    assert_button "Schedule for #{@label}"
    assert_equal ["draft", @at], c.reload.values_at(:status, :scheduled_for)
    assert_empty @calls
  end

  test "Send now asks first, and says that the date is ignored" do
    c = campaign(scheduled_for: @at)
    visit account_campaign_path(c)
    click_on "Send now"
    answer "confirm", "This sends to 3 subscribers right away and ignores the date, #{@label}. Cannot be undone. Continue?"
    assert_text "Campaign queued for sending."
    assert_not_equal "draft", c.reload.status
  end

  test "clearing the date of a scheduled campaign says that it's a draft again" do
    c = campaign(status: "scheduled", scheduled_for: @at)
    visit edit_account_campaign_path(c)
    pick ""
    click_on "Update Campaign"
    assert_text "This campaign is a draft again, so it won't go out until you schedule or send it."
    assert_equal ["draft", nil], c.reload.values_at(:status, :scheduled_for)
  end

  test "a date that has passed is refused in the form, and can be put right there" do
    c = campaign
    visit edit_account_campaign_path(c)
    pick 1.day.ago.strftime("%Y-%m-%dT%H:%M")
    click_on "Update Campaign"
    assert_text "Scheduled for has already passed. Pick a later time, or clear it."
    assert_nil c.reload.scheduled_for
    pick @at.strftime("%Y-%m-%dT09:00")
    click_on "Update Campaign"
    assert_button "Schedule for #{@label}"
  end

  test "scheduling over several days asks first, and the long buttons fit a phone" do
    cdp "Emulation.setDeviceMetricsOverride", width: 375, height: 667, deviceScaleFactor: 1, mobile: true
    @team.ses_configuration.update_columns(quota_max_send_24h: 10, quota_sent_last_24h: 0, quota_checked_at: Time.current, aws_account_id: "111122223333")
    now = Time.current
    Subscriber.insert_all!(Array.new(100) { |i| {team_id: @team.id, external_id: "p#{i}", email: "p#{i}@example.com", subscribed: true, created_at: now, updated_at: now} })
    @user.update!(time_zone: "Eastern Time (US & Canada)")
    c = campaign(scheduled_for: Time.utc(Time.current.year + 2, 11, 28, 17, 30))
    visit account_campaign_path(c)
    room = find(".campaign-show-hero__actions").evaluate_script("this.getBoundingClientRect().right")
    [/\ASchedule for Nov 28, \d+, 12:30 PM, over 12 days\z/, "Send now over 12 days"].each do |label|
      assert_operator find("button", text: label).evaluate_script("this.getBoundingClientRect().right"), :<=, room
    end
    assert page.evaluate_script("document.documentElement.scrollWidth === document.documentElement.clientWidth"), "it scrolls sideways"
    find("button", text: /\ASchedule for/).click
    answer "confirm", "goes to 103 subscribers as of now, over about 12 days. Each part goes out by itself. Schedule it?"
    assert_text "Goes out over about 12 days."
    assert_equal ["scheduled", true], c.reload.values_at(:status, :spread_over_days)
  end

  test "the longest Schedule button fits a phone" do
    cdp "Emulation.setDeviceMetricsOverride", width: 375, height: 667, deviceScaleFactor: 1, mobile: false
    @user.update!(time_zone: "Eastern Time (US & Canada)")
    c = campaign(scheduled_for: Time.utc(Time.current.year + 2, 11, 28, 17, 30))
    visit account_campaign_path(c)
    button = find("button", text: /\ASchedule for Nov 28, \d+, 12:30 PM\z/)
    right = button.evaluate_script("this.getBoundingClientRect().right")
    card = find(".campaign-show-hero").evaluate_script("this.getBoundingClientRect().right")
    assert_operator right, :<=, card - 16
    assert page.evaluate_script("document.documentElement.scrollWidth === document.documentElement.clientWidth"), "it scrolls sideways"

    # In a wider font, like the one a page has until ours is there.
    page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>button { letter-spacing: 4px }</style>')")
    assert_operator button.evaluate_script("this.getBoundingClientRect().right"), :<=, card - 16
    assert_operator button.evaluate_script("this.scrollWidth"), :<=, button.evaluate_script("this.clientWidth")
  end

  private

  # Set the way a browser's own date picker does. Typing the parts depends on
  # the machine's date format.
  def pick(value)
    page.execute_script(<<~JS, find_field("Scheduled for"), value)
      arguments[0].value = arguments[1]
      arguments[0].dispatchEvent(new Event("input", {bubbles: true}))
      arguments[0].dispatchEvent(new Event("change", {bubbles: true}))
    JS
  end

  def answer(value, question)
    within("#turbo-confirm") do
      assert_text question
      find("button[value='#{value}']").click
    end
    assert_no_selector "#turbo-confirm[open]"
  end

  def cdp(name, **options) = page.driver.browser.execute_cdp(name, **options)
end
