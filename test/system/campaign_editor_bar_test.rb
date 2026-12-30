require "application_system_test_case"

# The Update Campaign bar stays on the bottom of the window, over the form. Only
# a browser can say whether it hides the field someone is in.
class CampaignEditorBarTest < ApplicationSystemTestCase
  setup do
    user = FactoryBot.create(:onboarded_user)
    @campaign = user.current_team.campaigns.create!(subject: "Winter reading list",
      body_markdown: Array.new(60) { |i| "Line #{i}" }.join("\n"))
    login_as(user, scope: :user)
  end

  teardown { page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") }

  [[1440, 900], [390, 844]].each do |width, height|
    test "the bar never hides the field you are in at #{width}x#{height}" do
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: height, deviceScaleFactor: 1, mobile: false)

      visit edit_account_campaign_path(@campaign)
      assert_opens_on_subject(width)
      visit account_campaign_path(@campaign)
      click_on "Edit campaign"
      assert_opens_on_subject(width)

      [["#campaign_subject", "campaign_preheader"], ["#campaign_sender_address_id + p a", "campaign_delivery_format"]].each do |from, to|
        # Put the field under the bar, then tab into it.
        page.execute_script(<<~JS, from, to)
          const from = document.querySelector(arguments[0]), to = document.getElementById(arguments[1])
          window.scrollBy(0, to.getBoundingClientRect().bottom - window.innerHeight + 20)
          from.focus({preventScroll: true})
        JS
        page.driver.browser.action.send_keys(:tab).perform
        assert_above_bar to
      end

      page.execute_script("const editor = document.querySelector('.CodeMirror').CodeMirror; editor.focus(); editor.setCursor(0, 0)")
      page.driver.browser.action.send_keys(*[:arrow_down] * 45).perform
      assert_equal 45, page.evaluate_script("document.querySelector('.CodeMirror').CodeMirror.getCursor().line")
      assert_operator bottom_of(".CodeMirror-cursor"), :<=, top_of_bar
    end
  end

  private

  def assert_opens_on_subject(width)
    assert_above_bar "campaign_subject"
    # On a computer it moves no further than it has to.
    assert_operator page.evaluate_script("document.querySelector('.campaign-edit-header__title').getBoundingClientRect().top"), :>=, 0 if width > 1000
  end

  # Four pixels for the focus ring.
  def assert_above_bar(id)
    assert_selector "##{id}:focus"
    20.times { (bottom_of("##{id}") + 4 > top_of_bar) ? sleep(0.1) : break }
    assert_operator bottom_of("##{id}") + 4, :<=, top_of_bar, "#{id} is under the bar"
  end

  def bottom_of(selector) = page.evaluate_script("document.querySelector(arguments[0]).getBoundingClientRect().bottom", selector)

  def top_of_bar = page.evaluate_script("document.querySelector('.campaign-edit-actions').getBoundingClientRect().top")
end
