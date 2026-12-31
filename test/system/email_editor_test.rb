require "application_system_test_case"

# The block email editor in a real browser.
class EmailEditorTest < ApplicationSystemTestCase
  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
    @team.subscribers.create!(email: "ada@example.com", name: "Ada Lovelace", external_id: "a1", subscribed: true, custom_attributes: {"plan" => "Pro"})
    @campaign = @team.campaigns.create!(subject: "The blue bowls are back", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read))
    login_as(@user, scope: :user)
    Capybara.enable_aria_label = true
  end

  teardown { Capybara.enable_aria_label = false }

  def open_editor(width: 1440, height: 900)
    page.current_window.resize_to(width, height)
    visit editor_account_campaign_path(@campaign)
    assert_selector "iframe.email"
    # The sample's pictures don't exist, and the page shifts as each one fails.
    wait_until { js("!!E.canvas.host && E.state.html.length > 0 && [...F.images].every((i) => i.complete)") }
  end

  def js(code, *args) = page.evaluate_script("(function(){const E = document.getElementById('email-editor').editor, F = E.canvas.doc; return #{code}}).apply(null, arguments)", *args)

  def wait_until(seconds = 10)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    # A page that changed while it was read is read again on the next round.
    until (value = begin; yield; rescue Selenium::WebDriver::Error::StaleElementReferenceError; end)
      flunk "Waited #{seconds} seconds at #{caller(1..1).first}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep 0.05
    end
    value
  end

  def doc = js("E.doc")

  def block(type, nth = 0) = doc["blocks"].select { |b| b["type"] == type }[nth]["id"]

  def saved = wait_until { js("!E.autosave.pending && E.state.save.status") == "saved" } && @campaign.reload

  # Clicks inside the email, the way a person does.
  def click_block(id, inside = "h1,h2,h3,p,a,img")
    page.execute_script("const E = document.getElementById('email-editor').editor; document.querySelector('.stage').scrollTop += E.canvas.rectOf(arguments[0]).y + E.canvas.frame.getBoundingClientRect().top - 250", id)
    x, y = js("(() => { const f = E.canvas.frame.getBoundingClientRect(), r = E.canvas.node(arguments[0]).querySelector(arguments[1]).getBoundingClientRect(); return [f.x + r.left + 8, f.y + r.top + 10] })()", id, inside)
    actions.move_to_location(x.round, y.round).click.perform
    wait_until { js("E.state.selected") == id }
  end

  # Chooses a block and shows all its settings.
  def choose(id) = js("(E.select(arguments[0]), E.openPanel('block'), 1)", id)

  def actions = page.driver.browser.action

  def press(*keys)
    mods, rest = keys.partition { |k| %i[control shift alt].include?(k) }
    mods.each { |k| actions.key_down(k).perform }
    rest.each { |k| actions.send_keys(k).perform }
    mods.each { |k| actions.key_up(k).perform }
  end

  # Pictures and refused saves log a failed request, which these tests expect.
  # Chrome logs that it skipped our "Leave site?" question on a page nobody has
  # touched. That is not an error in the page.
  def errors_in_page = page.driver.browser.logs.get(:browser).select { |e| e.level == "SEVERE" }.map(&:message).grep_v(/Failed to load resource|'beforeunload' confirmation/)

  # Which files the page and the email have asked for, by family.
  def fonts_loaded = js("[...new Set([...F.fonts].filter((f) => f.status === 'loaded').map((f) => f.family.replace(/['\"]/g, '')))].sort()")

  test "a font of ours shows in the email, and the way Gmail shows it is one click away" do
    open_editor
    assert_no_selector "[aria-label='Fonts as in']"
    js("(E.setTheme({fonts: {heading: 'Fraunces'}}), E.openPanel('look'), 1)")
    wait_until { fonts_loaded == ["Fraunces"] }
    assert_text "Gmail and Outlook show Georgia."

    heading = "F.defaultView.getComputedStyle(F.querySelector('h1')).fontFamily"
    assert_equal "Fraunces, Georgia, \"Times New Roman\", serif", js(heading)
    within("[aria-label='Fonts as in']") { click_on "Gmail" }
    wait_until { js(heading) == "Georgia, \"Times New Roman\", serif" }
    click_on "Preview Apple Mail"
    wait_until { js(heading).start_with?("Fraunces") }

    # What is sent has the real one, from the host of its links.
    assert_equal({"heading" => "Fraunces"}, saved.body_blocks["theme"]["fonts"])
    assert js("E.state.html").include?("@font-face"), "the size counts them"
    click_on "Save to brand"
    assert_text "Brand saved"
    wait_until { @team.reload.brand_kit&.look == {"fonts" => {"heading" => "Fraunces"}} && js("!E.doc.theme || !Object.keys(E.doc.theme).length") }
    wait_until { js("E.state.html").include?("@font-face") }
    saved
    assert_includes EmailBlocks.compile(Campaign.find(@campaign.id)).html, "src:url(https://#{UnsubscribeUrlHelper.host_for(team: @team)}/fonts/fraunces-"
    assert_empty errors_in_page
  end

  test "with no AI key the editor is whole, and nothing points to an agent" do
    [[1440, 900], [390, 800]].each do |width, height|
      open_editor(width: width, height: height)
      assert_button "Outline"
      js("E.select(#{block("heading").to_json})")
      assert_no_text(/\bagent\b/i)
      assert_no_selector "[aria-label*=agent i], [placeholder*=agent i], #ask-here, .chat"
      # Its box would be an empty line across the next block's words.
      assert_no_selector ".ask-box"
      # The agent's shortcut doesn't open an agent that can't answer.
      press(:control, "j")
      assert_no_selector ".chat"
    end

    visit edit_account_campaign_path(@team.campaigns.create!(subject: "Notes", body_markdown: "Hi"))
    assert_text(/Section 1 · Content/i)
    assert_no_text(/\bagent\b|with AI/i)
  end

  test "the panel offers to set up the brand until there is one" do
    open_editor
    assert_link "Set up your brand", href: account_team_brand_path(@team)
    @team.create_brand_kit!(name: "Harbor")
    open_editor
    assert_button "Heading"
    assert_no_link "Set up your brand"
  end

  test "search starts a new email in the editor" do
    visit account_team_campaigns_path(@team)
    assert_difference("@team.campaigns.count", 1) do
      find("body").send_keys([:control, "k"])
      find(".search-palette__row", text: "New email").click
      click_button "Start from a blank email"
      assert_selector "iframe.email"
    end
  end

  test "typing, a move and a delete save, and undo in order with the keyboard" do
    open_editor
    states = [doc]
    click_block(block("heading"))
    press(:end)
    press(" today")
    states << wait_until { doc if doc != states.last }
    assert_match "The blue bowls are back today", states.last.to_s

    press(:alt, :arrow_down)
    states << wait_until { doc if doc != states.last }
    press(:escape)
    press(:delete)
    states << wait_until { doc if doc != states.last }
    assert_equal states.first["blocks"].size - 1, doc["blocks"].size
    assert_equal states.last.except("meta"), saved.body_blocks

    [2, 1, 0].each do |i|
      press(:control, "z")
      wait_until { doc == states[i] }
    end
    assert_equal "The blue bowls are back", js("F.querySelector('h1').textContent")
    assert_equal states.first.except("meta"), saved.body_blocks
    assert_empty errors_in_page
  end

  test "a redraw gives focus back at once, and Escape takes it at once, so no quick key is lost" do
    open_editor
    click_block(block("heading"))
    writing = page.evaluate_async_script(<<~JS)
      const done = arguments[0], E = document.getElementById("email-editor").editor, writing = () => !!E.canvas.doc.activeElement?.isContentEditable
      const before = writing()
      E.canvas.draw().then(() => { const drawn = writing(); E.canvas.leaveText(); done([before, drawn, writing()]) })
    JS
    assert_equal [true, true, false], writing
  end

  test "select all, type over it, undo: the words come back, and merge tags stay whole" do
    open_editor
    was = doc
    click_block(block("text"), "p")
    press(:control, "a")
    press("Oops")
    wait_until { doc.to_s.include?("<p>Oops</p>") }
    press(:control, "z")
    wait_until { doc == was }

    click_block(block("text"), "p")
    press(:end)
    press("!")
    wait_until { doc != was }
    assert_match(/Hi \{\{ first_name \| default: "there" \}\}, we opened/, doc["blocks"].find { |b| b["type"] == "text" }["props"]["text"])
    assert_empty errors_in_page
  end

  test "dragging a block moves it, and dragging from the panel adds one" do
    open_editor
    text = block("text")
    click_block(text, "p")
    grip = find(".grip")
    heading_top = js("E.canvas.rectOf(arguments[0]).y + E.canvas.frame.getBoundingClientRect().top", block("heading"))
    actions.move_to(grip.native).click_and_hold.move_by(20, -10).move_to_location(700, heading_top.round + 6).perform
    assert_selector ".drop"
    actions.release.perform
    wait_until { doc["blocks"].index { |b| b["id"] == text } < doc["blocks"].index { |b| b["type"] == "heading" } }

    before = doc["blocks"].size
    find("[role=tab]", text: "Add").click
    actions.move_to(find(".block", text: "Divider").native).click_and_hold.move_by(30, 10).move_to_location(700, 500).perform
    assert_selector ".drop"
    actions.release.perform
    wait_until { doc["blocks"].size == before + 1 }
    assert_empty errors_in_page
  end

  test "settings, personal details, links and pictures" do
    open_editor
    click_block(block("button"), "a")
    within ".left" do
      fill_in "Links to", with: "example.com/shelf"
      find_field("Links to").send_keys(:tab)
      fill_in "Label", with: "See the shelf"
    end
    wait_until { js("F.body.textContent").include?("See the shelf") }
    find_field("Corner radius").click
    press(:arrow_up)
    wait_until { doc["blocks"].find { |b| b["type"] == "button" }["style"]["radius"] }

    click_block(block("text"), "p")
    press(:control, :end)
    within(".blockbar") { click_on "Personalize" }
    within(".pop") do
      fill_in "Fallback for plan", with: "free"
      click_on "Insert plan"
    end
    wait_until { doc.to_s.include?('{{ plan | default: \"free\" }}') || doc.to_s.include?('{{ plan | default: "free" }}') }
    wait_until { js("F.body.textContent").include?("Pro") }

    press(:control, "a")
    within(".blockbar") { click_on "Link" }
    within(".pop") do
      fill_in "Link address", with: "hello@example.com"
      click_on "Apply"
    end
    wait_until { doc.to_s.include?("mailto:hello@example.com") }

    click_block(block("image"), "img")
    find("input[type=file]", visible: :all).attach_file(file_fixture("test-logo.png"))
    image = @team.email_images.last if wait_until { @team.email_images.any? && doc["blocks"].find { |b| b["type"] == "image" }["props"]["src"].include?("/e/") }
    assert_equal image.public_url, saved.body_blocks["blocks"].find { |b| b["type"] == "image" }["props"]["src"]
    assert_equal ["https://example.com/shelf", "See the shelf"], @campaign.body_blocks["blocks"].find { |b| b["type"] == "button" }["props"].values_at("href", "text")
    assert_empty errors_in_page
  end

  test "it also says so when the email was scheduled somewhere else after this page opened" do
    open_editor
    @campaign.update!(status: "scheduled", scheduled_for: 2.days.from_now)
    2.times do |i|
      fill_in "Subject", with: "Changed #{i}"
      assert_equal ["Changed #{i}", "draft"], [saved.subject, @campaign.status]
      assert_text "Unscheduled by your edit."
    end
    assert_empty errors_in_page
  end

  test "changing a scheduled email says that it is a draft again" do
    @campaign.update!(status: "scheduled", scheduled_for: 2.days.from_now)
    open_editor
    assert_selector ".pill", text: /scheduled/i
    assert_no_text "Unscheduled"
    fill_in "Subject", with: "Changed"
    assert_text "Unscheduled by your edit."
    assert_selector ".pill", text: /draft/i
    assert_equal ["Changed", "draft"], [saved.subject, @campaign.status]
    click_on "Schedule again"
    assert_current_path edit_account_campaign_path(@campaign)
    assert_empty errors_in_page
  end

  test "an email changed somewhere else asks which one to keep" do
    ruth = FactoryBot.create(:user, first_name: "Ruth", last_name: "Okafor")
    elsewhere = ->(changes) { PaperTrail.request(whodunnit: ruth.id) { @campaign.reload.update!(changes) } }
    open_editor
    elsewhere.call(subject: "From somewhere else")
    fill_in "Subject", with: "Mine"
    assert_text "Ruth Okafor changed this email"
    assert_equal "From somewhere else", @campaign.reload.subject
    click_on "Load the newer version"
    wait_until { js("E.doc.meta.subject") == "From somewhere else" }
    click_on "Undo"
    wait_until { saved.subject == "Mine" }

    elsewhere.call(subject: "Again")
    fill_in "Subject", with: "Still mine"
    click_on "Keep mine"
    wait_until { @campaign.reload.subject == "Still mine" }

    # Changes to different things need no question.
    wait_until { js("!E.autosave.pending") }
    elsewhere.call(preheader: "Added by Ruth")
    fill_in "Subject", with: "Mine again"
    wait_until { js("E.doc.meta.preheader") == "Added by Ruth" }
    assert_equal ["Mine again", "Added by Ruth"], [saved.subject, @campaign.preheader]
    assert_no_selector "dialog[open]"
    assert_empty errors_in_page
  end

  test "what can't be saved says why, points at the block and saves once it's fixed" do
    open_editor
    id = block("heading")
    click_block(id)
    press(:end)
    press(" {% if x %}")
    assert_selector ".banner", text: "Not saved. Heading:"
    press(:escape)
    js("E.select(null)")
    click_on "Go to block"
    wait_until { js("E.state.selected") == id }
    js("E.step('undo')")
    saved
    assert_no_selector ".banner"
  end

  test "the whole email can be built with the keyboard" do
    open_editor
    find("[role=tab]", text: "Outline").click
    heading = block("heading")
    find(".outline button", text: "Heading", match: :first).send_keys(:enter)
    wait_until { js("E.state.selected") == heading }
    at = doc["blocks"].index { |b| b["id"] == heading }
    press(:alt, :arrow_down)
    wait_until { doc["blocks"].index { |b| b["id"] == heading } == at + 1 }
    assert_equal "Heading", js("document.activeElement.querySelector('b').textContent"), "the outline keeps the focus after a move"
    find("[role=tab]", text: "Outline").send_keys(:arrow_right)
    assert_selector "[role=tab][aria-selected=true]", text: "Look"
    find("[role=tab]", text: "Look").send_keys(:arrow_left)
    click_on "Edit text"
    press("Now: ")
    wait_until { doc.to_s.include?("Now: ") }
    assert_equal ["textbox", "Heading text"], js("[F.activeElement.getAttribute('role'), F.activeElement.getAttribute('aria-label')]")
    assert_empty errors_in_page
  end

  test "a block added with + can be written in at once, and typing replaces the example words" do
    open_editor
    before = doc["blocks"].map { |b| b["id"] }
    added = -> { doc["blocks"].find { |b| before.exclude?(b["id"]) } }
    # Enter in a heading goes on in a new text.
    click_block(block("heading"))
    press(:end)
    press(:enter)
    wait_until { added.call && js("E.canvas.text?.isFocused && E.canvas.textFor === arguments[0]", added.call["id"]) }
    press("Next")
    wait_until { added.call["props"]["text"] == "<p>Next</p>" }

    before = doc["blocks"].map { |b| b["id"] }
    find("[aria-label='Add a block below']").click
    within(".pop") { click_on "Text" }
    wait_until { js("E.canvas.text?.isFocused") }
    press("Straight in")
    wait_until { added.call["props"]["text"] == "<p>Straight in</p>" }

    before = doc["blocks"].map { |b| b["id"] }
    find("[role=tab]", text: "Add").click
    within(".blocks") { click_on "Button" }
    wait_until { js("F.activeElement.getAttribute('role')") == "textbox" }
    press("Book now")
    wait_until { added.call["props"]["text"] == "Book now" }
    assert_empty errors_in_page
  end

  test "review lists what stops a send and leads to the audience" do
    open_editor
    find_field("Subject").click
    press(:control, "a")
    press(:backspace)
    click_on "Review"
    within("dialog") do
      assert_text "Fix before sending"
      click_on "No subject"
    end
    wait_until { js("document.activeElement.getAttribute('aria-label')") == "Subject" }
    press("Hello")
    saved
    click_on "Review"
    click_on "Choose recipients"
    assert_current_path edit_account_campaign_path(@campaign)
    assert_text "Who receives this campaign"
    assert_equal "Hello", @campaign.reload.subject
  end

  test "a missing footer leads to the blocks, and a problem with no place of its own is not a button" do
    blocks = @campaign.body_blocks["blocks"].reject { |b| b["type"] == "footer" }
    text = blocks.find { |b| b["type"] == "text" }
    blocks += Array.new(8) { |i| text.deep_dup.tap { |b| b.merge!("id" => "long#{i}")["props"]["text"] = "<p>#{"word " * 3_000}</p>" } }
    @campaign.update_columns(body_blocks: @campaign.body_blocks.merge("blocks" => blocks))
    open_editor
    click_on "Review"
    within("dialog") do
      assert_text "Too long for Gmail"
      assert_no_button "Too long for Gmail"
      click_on "No unsubscribe link"
    end
    assert_no_selector "dialog"
    assert_selector "[role=tab][aria-selected=true]", text: "Add"
  end

  test "review says once what the team has to set up, and offers a test only when it can go out" do
    open_editor
    count = find(".top .count").text.to_i
    click_on "Review"
    within("dialog") do
      assert_text "Fix before sending"
      assert_selector ".check", count: count
      assert_link "Verify a sender address", href: account_team_sender_addresses_path(@team)
      assert_no_button "Send me a test"
      click_on "Close"
    end

    # Done in another tab.
    @campaign.update_columns(sender_address_id: @team.sender_addresses.create!(email: "ruth@example.com", verified: true, ses_status: "verified").id)
    click_on "Review"
    within("dialog") do
      assert_button "Send me a test"
      assert_no_text "Verify a sender address"
    end
    assert_selector ".env", text: "ruth@example.com"
  end

  test "on a phone, the same email can be changed from the sheets" do
    open_editor(width: 500, height: 844)
    within(".dock") { click_on "Look" }
    assert_selector ".left", text: "Colors"
    within(".dock") { click_on "Add" }
    before = doc["blocks"].size
    find(".block", text: "Quote").click
    wait_until { doc["blocks"].size == before + 1 }
    within(".dock") { click_on "Edit" }
    within(".box-sheet") { click_on "All settings" }
    fill_in "Who said it", with: "Dana"
    wait_until { saved.body_blocks.to_s.include?("Dana") }
    assert_empty errors_in_page
  end

  test "nothing in the rows above the email is cut off on a phone" do
    open_editor(width: 390, height: 844)
    cut = js("[...document.querySelectorAll('.top button, .top a, .meta-row button, .meta-row .weight')].filter((e) => e.scrollWidth > e.clientWidth + 1 || e.getBoundingClientRect().right > innerWidth).map((e) => e.textContent)")
    assert_empty cut
  end

  [[500, 700], [870, 768], [1024, 768], [1440, 900]].each do |width, height|
    test "nothing scrolls sideways or overlaps at #{width} pixels" do
      open_editor(width: width, height: height)
      gaps = js("(() => { const r = [...document.querySelectorAll('.top button, .top a')].map((e) => e.getBoundingClientRect()); return r.slice(1).map((b, i) => b.left - r[i].right) })()")
      assert_operator gaps.min, :>=, -1, gaps.inspect
      assert_operator js("document.documentElement.scrollWidth - innerWidth"), :<=, 0
      assert_operator js("Math.max(...[...F.querySelectorAll('#host *')].map((e) => e.getBoundingClientRect().right)) - F.documentElement.clientWidth"), :<=, 1
    end
  end

  test "a phone photo is made smaller and a see-through WebP becomes a PNG before they upload" do
    open_editor
    results = page.evaluate_async_script(<<~JS)
      const done = arguments[0], E = document.getElementById("email-editor").editor
      const picture = async (name, type, w, h, clear) => {
        const c = Object.assign(document.createElement("canvas"), {width: w, height: h}), x = c.getContext("2d")
        x.fillStyle = "#246"; x.fillRect(0, 0, clear ? w / 2 : w, h)
        return new File([await new Promise((r) => c.toBlob(r, type))], name, {type})
      }
      const run = async () => {
        const sizes = []
        // One at a time, as the editor does it.
        for (const a of [["photo.jpeg", "image/jpeg", 4032, 3024], ["cut.webp", "image/webp", 600, 300, true], ["full.webp", "image/webp", 600, 300]]) {
          const i = new Image(); i.src = new URL(await E.upload(await picture(...a))).pathname; await i.decode(); sizes.push([i.naturalWidth, i.naturalHeight])
        }
        return sizes
      }
      run().then(done, (e) => done(String(e)))
    JS
    assert_equal [[1200, 900], [600, 300], [600, 300]], results
    assert_equal %w[image/jpeg image/png image/jpeg], @team.email_images.order(:id).map { |i| i.file.content_type }
  end

  test "a detail the email didn't use yet is fetched when someone types its tag" do
    open_editor
    refute_includes js("JSON.stringify(E.page.people)"), "Pro"
    fill_in "Subject", with: "Your {{ plan }} plan"
    wait_until { js("E.state.person.values.plan") == "Pro" }
    assert_equal "Ada Lovelace", js("E.state.person.label")
    wait_until { find("h1.subject").text == "Your Pro plan" }
    assert_empty errors_in_page
  end

  test "a block with an odd tag name can still be typed in" do
    @campaign.update!(body_blocks: {"v" => 1, "theme" => {}, "blocks" => [
      {"id" => "odd", "type" => "text", "props" => {"text" => "<p>Hi {{ constructor }}</p>"}, "style" => {}, "mobile" => {}}
    ]})
    open_editor
    click_block("odd", "p")
    press(:control, :end)
    press(" there")
    wait_until { doc["blocks"][0]["props"]["text"] == "<p>Hi {{ constructor }} there</p>" }
    assert_includes js("F.body.textContent"), "constructor missing"
    assert_empty errors_in_page
  end

  test "a small PNG stays a PNG and loses where it was taken" do
    chunk = ->(type, data) { [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N") }
    png = file_fixture("test-logo.png").binread
    # Text goes right after the header, which is always 33 bytes.
    tagged = png.byteslice(0, 33) + chunk.call("tEXt", "Location\0place-44.9778") + png.byteslice(33..)
    open_editor
    page.evaluate_async_script(<<~JS, Base64.strict_encode64(tagged))
      const [data, done] = arguments, E = document.getElementById("email-editor").editor
      const file = new File([Uint8Array.from(atob(data), (c) => c.charCodeAt(0))], "logo.png", {type: "image/png"})
      E.upload(file).then(done, (e) => done(String(e)))
    JS
    file = @team.email_images.last.file
    assert_equal "image/png", file.content_type
    refute_includes file.download, "place-44.9778"
  end

  test "whole look of one email can become the brand" do
    @team.create_brand_kit!(name: "Northlight", look: {"button" => {"radius" => 0}})
    open_editor
    click_on "Look"
    page.execute_script("document.getElementById('email-editor').editor.setColor('primary', '#1d4ed8', 'Primary')")
    click_on "Save to brand"
    assert_text "Brand saved"

    look = @team.reload.brand_kit.look
    assert_equal ["#1d4ed8", 0], [look.dig("colors", "primary"), look.dig("button", "radius")]
    assert_equal "#1d4ed8", js("E.look.colors.primary")
    assert_empty saved.body_blocks["theme"]
    assert_no_button "Save to brand"
  end

  test "whole logo block shows only the settings that count" do
    open_editor
    choose(block("logo"))
    assert_field "Text size"
    assert_no_field "Logo width"

    @team.create_brand_kit!(name: "Northlight", logo_url: "https://a.example/x.png", logo_width: 180)
    open_editor
    click_block block("logo"), "img"
    assert_field "Logo width", with: "180"
    assert_no_field "Text size"
    click_on "Name"
    assert_field "Text size"
    assert_equal "name", js("E.hit.block.props.show")
  end

  test "a coupon is typed in place, and columns take a background and a narrow side" do
    open_editor
    click_block(block("heading"))
    find("[role=tab]", text: "Add").click
    within(".blocks") { click_on "Coupon" }
    wait_until { js("F.activeElement.getAttribute('aria-label')") == "Coupon text" }
    press("BOWLS20")
    wait_until { doc["blocks"].find { |b| b["type"] == "coupon" }&.dig("props", "text") == "BOWLS20" }

    # The tag itself is edited, never the code of the person in the preview.
    coupon = block("coupon")
    js("(E.edit([{op: 'update', id: arguments[0], props: {text: '{{ plan }}'}}], {label: 'Tag'}), 1)", coupon)
    js("(E.select(null), 1)")
    wait_until { js("E.canvas.node(arguments[0]).innerText.trim()", coupon) == "Pro" }
    click_block(coupon, "p")
    wait_until { js("E.canvas.textFor === arguments[0] && E.canvas.text?.isFocused || F.activeElement.innerText === '{{ plan }}'", coupon) }
    press(:end)
    press("X")
    wait_until { doc["blocks"].find { |b| b["id"] == coupon }.dig("props", "text") == "{{ plan }}X" }

    pair = block("columns", 1)
    choose(pair)
    click_on "1 : 4", match: :first
    fill_in "Column 1 background, your own color", with: "#23408e\t"
    wait_until { js("[...E.canvas.node(arguments[0]).querySelectorAll('table')].some((el) => F.defaultView.getComputedStyle(el).backgroundColor === 'rgb(35, 64, 142)')", pair) }
    js("(E.edit([{op: 'update', id: arguments[0], style: {bg2: 'tint', bg3: 'tint'}}], {label: 'Colors'}), E.setColumns(E.hit.block, 3), E.setColumns(E.hit.block, 2), 1)", pair)
    style = saved.body_blocks["blocks"].find { |b| b["id"] == pair }["style"]
    assert_equal ["narrow-left", "#23408e"], style.values_at("ratio", "bg1")
    assert_equal ["tint", nil], style.values_at("bg2", "bg3")
    assert_empty errors_in_page
  end

  test "the footer stays last, and there is only one" do
    open_editor
    footer = block("footer")
    js("E.select(arguments[0])", footer)
    assert_no_button "Add a block below"
    within(".blocks") { click_on "Divider" }
    wait_until { doc["blocks"][-2]["type"] == "divider" }
    assert_equal footer, doc["blocks"].last["id"]

    within(".blocks") { click_on "Footer" }
    assert_text "An email has one footer"
    js("E.select(arguments[0])", footer)
    within(".blockbar") { click_on "Up" }
    assert_text "The footer always comes last"
    within(".blockbar") { click_on "Duplicate" }
    assert_text "An email has one footer"
    assert_equal footer, js("E.state.selected")
    assert_equal [footer], doc["blocks"].select { |b| b["type"] == "footer" }.map { |b| b["id"] }
    assert_equal footer, saved.body_blocks["blocks"].last["id"]
  end

  test "a read while the page changes is read again" do
    skip "Selenium only" if use_cuprite?
    open_editor
    http = page.driver.browser.send(:bridge).http
    http.define_singleton_method(:call) do |*|
      singleton_class.remove_method(:call)
      raise Selenium::WebDriver::Error::WebDriverError, "aborted by navigation: Inspected target navigated or closed"
    end
    assert_equal 2, wait_until { js("1 + 1") }
  end
end
