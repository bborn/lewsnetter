require "application_system_test_case"

# What fits on a phone depends on fonts and padding, so these measure the page
# in Chrome. A window can't be narrower than about 500 pixels, so the size is
# emulated.
class PhoneLayoutTest < ApplicationSystemTestCase
  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @campaign = @team.campaigns.create!(subject: "Author evening on Friday", body_markdown: "Hello",
      status: "scheduled", scheduled_for: Time.utc(2030, 1, 5, 12, 30))
    login_as(@user, scope: :user)
  end

  teardown { page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") }

  [[390, 844], [375, 667]].each do |width, height|
    test "the end of the phone menu can be reached at #{width}x#{height}" do
      phone(width, height)
      visit account_team_path(@team)
      # Without the slide it is in place at once.
      page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>*{transition:none!important}</style>')")
      open_mobile_menu
      within("#mobile-menu-backdrop") do
        ["Team Members", "Logout"].each do |text|
          link = find("a, button", text: text)
          scroll_to link
          assert page.evaluate_script(<<~JS, link), "#{text} is off the screen"
            (() => {
              const link = arguments[0], {left, top, height} = link.getBoundingClientRect()
              return link.contains(document.elementFromPoint(left + 20, top + height / 2))
            })()
          JS
        end
      end
    end
  end

  test "the home screen fits a phone" do
    phone(390, 844)
    visit account_team_path(@team)
    assert_headings_inside_card "Subject", "Status", "Recipients"
    subject, status = ["Subject", "Status"].map { |name| heading(name).evaluate_script("this.getBoundingClientRect().width") }
    assert_operator subject, :>, status

    value = find("div", text: /\AJan 5, 12:30 PM\z/)
    assert_equal value.evaluate_script("this.clientWidth"), value.evaluate_script("this.scrollWidth"), "the date is cut"
  end

  test "the campaigns list fits a phone, and what it leaves out is on the campaign's page" do
    visit account_team_campaigns_path(@team)
    within("main table") { assert_link "Edit" }

    phone(390, 844)
    assert_headings_inside_card "Subject", "Status", "Recipients"
    within("main table") do
      assert_no_text(/date/i)
      assert_no_link "Edit"
      assert_no_button "Delete"
      click_on @campaign.subject
    end
    assert_link "Edit campaign"
    assert_button "Remove Campaign"
  end

  test "a long breadcrumb scrolls by itself, and Search stays on the screen" do
    phone(390, 844)
    visit edit_account_campaign_path(@campaign)
    assert_operator right_edge(find(".search-palette-chip")), :<=, 390
    breadcrumb = find("nav > .breadcrumb")
    assert_operator breadcrumb.evaluate_script("this.scrollWidth"), :>, breadcrumb.evaluate_script("this.clientWidth")
    assert_operator right_edge(breadcrumb), :<=, find(".search-palette-chip").evaluate_script("this.getBoundingClientRect().left")
  end

  test "the footer's links line up in columns on a phone" do
    logout
    phone(390, 844)
    visit new_user_session_path
    lefts = all("footer nav a").map { |link| link.evaluate_script("this.getBoundingClientRect().left").round }
    assert_operator lefts.size, :>, 3
    assert_equal lefts.first(3).cycle.first(lefts.size), lefts
  end

  private

  def phone(width, height)
    page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: height, deviceScaleFactor: 1, mobile: false)
  end

  def right_edge(element) = element.evaluate_script("this.getBoundingClientRect().right")

  # Capitals come from CSS, so the text on screen may be in either case.
  def heading(name) = find("main th", text: /\A#{name}\z/i)

  def assert_headings_inside_card(*names)
    card = right_edge(find("main table").ancestor("[class*=overflow]", match: :first))
    names.each do |name|
      text_ends = heading(name).evaluate_script("(() => { const text = document.createRange(); text.selectNodeContents(this); return text.getBoundingClientRect().right })()")
      assert_operator text_ends, :<=, card, "#{name} runs off the card"
    end
    assert_operator right_edge(find("main table")), :<=, card + 1
  end
end
