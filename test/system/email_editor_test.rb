require "application_system_test_case"
require "support/accepted_pictures"

# The block email editor in a real browser.
class EmailEditorTest < ApplicationSystemTestCase
  include AcceptedPictures

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
    @team.subscribers.create!(email: "ada@example.com", name: "Ada Lovelace", external_id: "a1", subscribed: true, custom_attributes: {"plan" => "Pro"})
    @campaign = @team.campaigns.create!(subject: "The blue bowls are back", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read))
    accept_pictures(@campaign)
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
    until (value = yield)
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

  def actions = page.driver.browser.action

  def press(*keys)
    mods, rest = keys.partition { |k| %i[control shift alt].include?(k) }
    mods.each { |k| actions.key_down(k).perform }
    rest.each { |k| actions.send_keys(k).perform }
    mods.each { |k| actions.key_up(k).perform }
  end

  # Pictures and refused saves log a failed request, which these tests expect.
  def errors_in_page = page.driver.browser.logs.get(:browser).select { |e| e.level == "SEVERE" }.map(&:message).grep_v(/Failed to load resource/)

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
    actions.move_to(find(".block", text: "Divider").native).click_and_hold.move_by(30, 10).move_to_location(700, 500).perform
    assert_selector ".drop"
    actions.release.perform
    wait_until { doc["blocks"].size == before + 1 }
    assert_empty errors_in_page
  end

  test "settings, personal details, links and pictures" do
    open_editor
    click_block(block("button"), "a")
    fill_in "Links to", with: "example.com/shelf"
    find("body").send_keys(:tab)
    fill_in "Label", with: "See the shelf"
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

  # What an agent does over MCP, in another place than this page.
  def agent_edits(*ops)
    campaign = Campaign.find(@campaign.id)
    context = Mcp::Tool::Context.new(user: @user, team: Team.find(@team.id))
    Mcp::Tools::Emails::Edit.new.invoke(arguments: {"id" => campaign.id, "revision" => EmailBlocks::Autosave.revision(campaign), "ops" => ops.map(&:deep_stringify_keys)}, context: context)
  end

  def loaded = page.evaluate_script("performance.getEntriesByType('resource').map((r) => r.name)") + js("F.defaultView.performance.getEntriesByType('resource').map((r) => r.name)")

  def waiting_boxes = js("[...F.querySelectorAll('.lw-wait span')].map((s) => s.textContent)")

  def press_in_box(label, nth = 0) = js("([...F.querySelectorAll('.lw-wait')][arguments[0]].querySelectorAll('button')[arguments[1]].click(), 1)", nth, {"Use it" => 0, "Remove" => 1}[label])

  test "a picture an agent put in shows its address and loads nothing until someone presses Use it" do
    plain, tagged = "https://outside.example/a.jpg?who=ada%40example.com", "https://outside.example/{{ first_name }}.jpg"
    agent_edits({op: "insert", index: 0, block: {id: "one", type: "image", props: {src: plain, alt: "One", href: "https://example.com"}}},
      {op: "insert", index: 1, block: {id: "two", type: "image", props: {src: tagged, alt: "Two"}}})
    open_editor
    assert_equal [plain, tagged], waiting_boxes
    assert_equal 2, js("E.stops").count { |stop| stop["title"] == "A picture is waiting for a person" }

    # A person's own saves, a copy and undo and redo don't say yes for them.
    click_block(block("heading"), "h1")
    press(" today")
    js("(E.select('two'), E.duplicate(), 1)")
    saved
    3.times { js("(E.step('undo'), 1)") }
    3.times { js("(E.step('redo'), 1)") }
    saved
    assert_equal [plain, tagged, tagged], wait_until { waiting_boxes if waiting_boxes.size == 3 }
    assert_equal [plain, tagged], EmailBlocks.waiting_pictures(@campaign)
    assert_empty loaded.grep(/outside\.example/)

    press_in_box("Use it")
    wait_until { waiting_boxes == [tagged, tagged] }
    wait_until { AcceptedPicture.exists?(team: @team, address: plain, user: @user, campaign: nil) }
    wait_until { js("[...F.images].some((i) => i.src === arguments[0])", plain) }

    2.times { |i| press_in_box("Remove") && wait_until { waiting_boxes.size == 1 - i } }
    assert_empty EmailBlocks.waiting_pictures(saved)
    refute_includes @campaign.body_blocks.to_s, tagged
    visit current_path
    wait_until { js("!!E.canvas.host") && js("[...F.images].some((i) => i.src === arguments[0])", plain) }
    assert_empty waiting_boxes
    assert_empty errors_in_page
  end

  test "a picture an agent adds while the editor is open waits too, and the settings have the same choice" do
    open_editor
    agent_edits({op: "insert", index: 0, block: {id: "one", type: "image", props: {src: "https://outside.example/a.jpg", alt: "One"}}})
    # The next save finds the agent's version and works it in.
    fill_in "Subject", with: "Changed"
    wait_until { waiting_boxes == ["https://outside.example/a.jpg"] }
    saved
    assert_empty loaded.grep(/outside\.example/)
    js("(E.select('one'), 1)")
    within(".right .waiting") { click_on "Use it" }
    wait_until { waiting_boxes.empty? }
    assert_no_selector ".waiting"
    wait_until { EmailBlocks.waiting_pictures(@campaign.reload).empty? }
    assert_empty errors_in_page
  end

  test "a picture someone agreed to goes back to a gray box while an agent's edit changes its address" do
    photo = "https://mine.example/{{ first_name }}.jpg"
    open_editor
    js("(E.select(arguments[0]), 1)", block("image"))
    fill_in "Picture address", with: "#{photo}\n"
    wait_until { js("[...F.images].some((i) => i.src === 'https://mine.example/Ada.jpg')") }
    saved
    agent_edits({op: "insert", index: 0, block: {id: "sneak", type: "text", props: {text: "<p>{% assign first_name = email %}Hi</p>"}}})
    fill_in "Subject", with: "Changed"
    wait_until { waiting_boxes == [photo] }
    assert_equal ["Remove"], js("[...F.querySelectorAll('.lw-wait button')].map((b) => b.textContent)")
    assert_match(/gives “first_name” another value/, js("F.querySelector('.lw-wait p').textContent"))
    wait_until { js("E.stops").any? { |stop| stop["title"].include?("address changes") } }

    js("(E.select('sneak'), E.remove(), 1)")
    wait_until { waiting_boxes.empty? }
    assert_empty EmailBlocks.waiting_pictures(saved)

    js("(E.select(arguments[0]), 1)", block("image"))
    fill_in "Picture address", with: "{{ photo }}\n"
    assert_text "The address comes from each subscriber’s details"
    assert_empty errors_in_page
  end

  test "an address someone puts in themselves is one they said yes to" do
    open_editor
    js("(E.select(arguments[0]), 1)", block("image"))
    fill_in "Picture address", with: "https://mine.example/{{ first_name }}.jpg\n"
    wait_until { js("[...F.images].some((i) => i.src === 'https://mine.example/Ada.jpg')") }
    assert_empty waiting_boxes
    assert_empty EmailBlocks.waiting_pictures(saved)
    assert_equal @campaign, AcceptedPicture.find_by!(address: "https://mine.example/{{ first_name }}.jpg").campaign
  end

  test "it also says so when the email was scheduled somewhere else after this page opened" do
    open_editor
    @campaign.update!(status: "scheduled", scheduled_for: 2.days.from_now)
    2.times do |i|
      fill_in "Subject", with: "Changed #{i}"
      assert_equal ["Changed #{i}", "draft"], [saved.subject, @campaign.status]
      assert_text "You changed it, so it’s a draft again and won’t go out by itself."
    end
    assert_empty errors_in_page
  end

  test "changing a scheduled email says that it is a draft again" do
    @campaign.update!(status: "scheduled", scheduled_for: 2.days.from_now)
    open_editor
    assert_selector ".pill", text: /goes out/i
    assert_no_text "a draft again"
    fill_in "Subject", with: "Changed"
    assert_text "You changed it, so it’s a draft again and won’t go out by itself."
    assert_selector ".pill", text: /draft/i
    assert_equal ["Changed", "draft"], [saved.subject, @campaign.status]
    click_on "Schedule it again"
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
    click_on "Show me"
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
    click_on "Write in this heading"
    press("Now: ")
    wait_until { doc.to_s.include?("Now: ") }
    assert_equal ["textbox", "Heading text"], js("[F.activeElement.getAttribute('role'), F.activeElement.getAttribute('aria-label')]")
    assert_empty errors_in_page
  end

  test "review lists what stops a send and leads to the audience" do
    open_editor
    fill_in "Subject", with: ""
    click_on "Review"
    within("dialog") do
      assert_text "to fix first"
      click_on "No subject"
    end
    wait_until { js("document.activeElement.getAttribute('aria-label')") == "Subject" }
    press("Hello")
    saved
    click_on "Review"
    click_on "Choose who gets it"
    assert_current_path edit_account_campaign_path(@campaign)
    assert_text "Who receives this campaign"
    assert_equal "Hello", @campaign.reload.subject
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
    fill_in "Who said it", with: "Dana"
    wait_until { saved.body_blocks.to_s.include?("Dana") }
    assert_empty errors_in_page
  end

  [[500, 700], [1024, 768], [1440, 900]].each do |width, height|
    test "nothing scrolls sideways at #{width} pixels" do
      open_editor(width: width, height: height)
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
    click_on "Make this your brand"
    assert_text "Your brand has this look now. Emails with a look of their own keep it."

    look = @team.reload.brand_kit.look
    assert_equal ["#1d4ed8", 0], [look.dig("colors", "primary"), look.dig("button", "radius")]
    assert_equal "#1d4ed8", js("E.look.colors.primary")
    assert_empty saved.body_blocks["theme"]
    assert_no_button "Make this your brand"
  end

  test "whole logo block shows only the settings that count" do
    open_editor
    page.execute_script("document.getElementById('email-editor').editor.select(arguments[0])", block("logo"))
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
end
