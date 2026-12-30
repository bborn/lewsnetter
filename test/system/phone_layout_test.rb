require "application_system_test_case"

# What fits on a phone depends on fonts and padding, so these measure the page
# in Chrome. A window can't be narrower than about 500 pixels, so the size is
# emulated.
class PhoneLayoutTest < ApplicationSystemTestCase
  setup do
    @user = FactoryBot.create(:onboarded_user)
    @user.update!(time_zone: "UTC")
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

  test "a segment's count, Download CSV and sort fit a phone" do
    @team.subscribers.create!(email: "ann@example.com")
    phone(375, 667)
    visit account_segment_path(@team.segments.create!(name: "Everybody"))
    assert_button "Download CSV"
    assert page.evaluate_script("document.documentElement.scrollWidth === document.documentElement.clientWidth"), "it scrolls sideways"
  end

  test "the home screen fits a phone" do
    phone(390, 844)
    visit account_team_path(@team)
    assert_headings_inside_card "Subject", "Status", "Recipients"
    subject, status = ["Subject", "Status"].map { |name| heading(name).evaluate_script("this.getBoundingClientRect().width") }
    assert_operator subject, :>, status

    value = find("div", text: /\AJan 5, 2030, 12:30 PM UTC\z/)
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

  test "a phone shows only the current page's name in the breadcrumb, and Search stays on the screen" do
    @campaign.update!(subject: "Everything new at the shop this winter, and what we are reading")
    visit account_campaign_path(@campaign)
    assert_equal ["DASHBOARD", "CAMPAIGNS", @campaign.subject.upcase], shown_in_breadcrumb

    phone(390, 844)
    assert_equal [@campaign.subject.upcase], shown_in_breadcrumb
    name = find("nav > .breadcrumb > li:last-child span")
    assert_equal "ellipsis", name.evaluate_script("getComputedStyle(this).textOverflow")
    assert_operator name.evaluate_script("this.scrollWidth"), :>, name.evaluate_script("this.clientWidth")
    assert_operator right_edge(name), :<=, find(".search-palette-chip").evaluate_script("this.getBoundingClientRect().left")
    assert_operator right_edge(find(".search-palette-chip")), :<=, 390

    # What a screen reader is told. The phone menu is closed, so these links are
    # the breadcrumb's.
    read_out = page.driver.browser.execute_cdp("Accessibility.getFullAXTree")["nodes"]
      .filter_map { |node| node.dig("name", "value")&.upcase if !node["ignored"] && node.dig("role", "value") == "link" }
    assert_empty ["DASHBOARD", "CAMPAIGNS"] - read_out

    page.execute_script("document.querySelector('nav > .breadcrumb > li:nth-child(2) a').focus()")
    assert_equal ["CAMPAIGNS", @campaign.subject.upcase], shown_in_breadcrumb
    assert_link "Back", href: account_team_campaigns_path(@team)
  end

  test "on a tablet the pages above stay whole, and only the current page's name is cut" do
    @campaign.update!(subject: "Everything new at the shop this winter, and what we are reading")
    phone(768, 1024)
    visit account_campaign_path(@campaign)
    assert_equal ["DASHBOARD", "CAMPAIGNS", @campaign.subject.upcase], shown_in_breadcrumb
    links = all("nav > .breadcrumb > li:not(:last-child) a")
    assert_equal 2, links.size
    links.each do |link|
      assert_equal link.evaluate_script("this.clientWidth"), link.evaluate_script("this.scrollWidth"), "#{link.text} is cut"
    end
    name = find("nav > .breadcrumb > li:last-child span")
    assert_operator name.evaluate_script("this.scrollWidth"), :>, name.evaluate_script("this.clientWidth")
    assert_operator right_edge(name), :<=, find(".search-palette-chip").evaluate_script("this.getBoundingClientRect().left")
  end

  test "on a tablet a long campaign name is cut above its edit page, not run under Search" do
    @campaign.update!(subject: "Everything new at the shop this winter, and what we are reading")
    phone(768, 1024)
    visit edit_account_campaign_path(@campaign)
    current = find("nav > .breadcrumb > li:last-child span")
    assert_equal "EDIT", current.text
    assert_equal current.evaluate_script("this.clientWidth"), current.evaluate_script("this.scrollWidth"), "Edit is cut"
    assert_operator right_edge(current), :<=, find(".search-palette-chip").evaluate_script("this.getBoundingClientRect().left")
  end

  test "Preview as is stacked on a phone, inside its card" do
    @campaign.update!(status: "draft", scheduled_for: nil, sender_address: create(:sender_address, team: @campaign.team, verified: true))
    phone(390, 844)
    visit account_campaign_path(@campaign)
    input, button = find("[name=preview_as]"), find("input[value='Send as']")
    card = find(".campaign-show-hero").evaluate_script("(() => { const s = getComputedStyle(this); return this.getBoundingClientRect().right - parseFloat(s.paddingRight) })()")
    [input, button].each { |element| assert_operator right_edge(element), :<=, card + 0.5 }
    assert_operator button.evaluate_script("this.getBoundingClientRect().top"), :>=, input.evaluate_script("this.getBoundingClientRect().bottom")
  end

  test "the Markdown toolbar is one row where it fits, and wraps from the left on a phone" do
    visit edit_account_campaign_path(@campaign)
    assert_equal 1, toolbar_rows.size
    phone(390, 844)
    starts = toolbar_rows
    assert_equal 2, starts.size
    assert_equal 1, starts.uniq.size, "a row starts away from the left edge"
  end

  [390, 375].each do |width|
    test "the Advanced row is one line with its note below at #{width}px" do
      phone(width, 844)
      visit edit_account_campaign_path(@campaign)
      summary = find(".campaign-edit-disclosure__summary")
      2.times do
        name, title, note = advanced_row
        [name, title, note].each { |text| assert_equal 1, text["lines"], "#{text["text"]} wraps" }
        assert_operator title["left"], :>, name["right"]
        assert_operator title["top"], :<, name["bottom"]
        assert_operator note["top"], :>=, title["bottom"]
        assert_operator note["right"], :<=, right_edge(summary)
        summary.click
      end
    end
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

  # The breadcrumb's names that take up room on the screen, in capitals.
  def shown_in_breadcrumb
    page.evaluate_script(<<~JS)
      [...document.querySelectorAll("nav > .breadcrumb > li")]
        .filter((item) => item.getBoundingClientRect().width > 1).map((item) => item.innerText.trim().toUpperCase())
    JS
  end

  # Where each row of buttons starts.
  def toolbar_rows
    assert_selector ".editor-toolbar button.table"
    page.evaluate_script(<<~JS)
      Object.values(Object.groupBy(
        [...document.querySelectorAll(".editor-toolbar button")].filter((button) => button.offsetParent).map((button) => button.getBoundingClientRect()),
        ({top}) => Math.round(top)
      )).map((row) => Math.round(Math.min(...row.map(({left}) => left))))
    JS
  end

  # "Advanced", "Show raw MJML" and the note: where the text is, and on how many lines.
  def advanced_row
    page.evaluate_script(<<~JS)
      [...document.querySelector(".campaign-edit-disclosure__summary").childNodes].filter((node) => node.textContent.trim()).map((node) => {
        const range = document.createRange()
        range.selectNodeContents(node)
        const {left, right, top, bottom} = range.getBoundingClientRect()
        const lines = new Set([...range.getClientRects()].filter(({width}) => width > 0).map(({top}) => Math.round(top))).size
        return {text: node.textContent.trim(), left, right, top, bottom, lines}
      })
    JS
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
