require "application_system_test_case"
require "support/scripted_agent"
require "support/ai_limits"

# The agent and a person in the same email, in a real browser. The model's
# replies are scripted. Everything else is the real thing, sockets included.
class EmailEditorAgentTest < ApplicationSystemTestCase
  include ScriptedAgent
  include AILimits

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
    @campaign = @team.campaigns.create!(subject: "The blue bowls are back", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read))
    @heading, @text = %w[heading text].map { |type| @campaign.body_blocks["blocks"].find { |b| b["type"] == type }["id"] }
    login_as(@user, scope: :user)
    Capybara.enable_aria_label = true
  end

  teardown { Capybara.enable_aria_label = false }

  def open_editor(width: 1440, height: 900)
    page.current_window.resize_to(width, height)
    visit editor_account_campaign_path(@campaign)
    wait_until { js("!!E.canvas.host && E.state.html.length > 0 && [...F.images].every((i) => i.complete)") }
    # Listening for edits by agents.
    wait_until { js("E.agent.once === true") }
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

  def shown(id) = js("E.doc.blocks.find((b) => b.id === arguments[0])?.props.text", id)

  def saved(id)
    wait_until { js("!E.autosave.pending && E.state.save.status") == "saved" }
    @campaign.reload.body_blocks["blocks"].find { |b| b["id"] == id }&.dig("props", "text")
  end

  def edit(label, *ops) = tool_call(:emails_edit, label: label, revision: EmailBlocks::Autosave.revision(@campaign.reload), ops: ops)

  def write(id, text) = {"op" => "update", "id" => id, "props" => {"text" => text}}

  def outside_agent(label, *ops)
    context = Mcp::Tool::Context.new(user: @user, team: @team)
    Mcp::Tools::Emails::Edit.new.invoke(arguments: {"id" => @campaign.id, "label" => label, "revision" => EmailBlocks::Autosave.revision(@campaign.reload), "ops" => ops}, context: context)
  end

  # Chrome logs that it skipped our "Leave site?" question on a page nobody has
  # touched. That is not an error in the page.
  def errors_in_page = page.driver.browser.logs.get(:browser).select { |e| e.level == "SEVERE" }.map(&:message).grep_v(/Failed to load resource|'beforeunload' confirmation/)

  test "nothing in the top bar lies on top of anything else" do
    @campaign.body_blocks["theme"]["fonts"] = {"heading" => "Fraunces", "body" => "Fraunces"}
    @campaign.update!(subject: "The blue bowls are back in the shop this week", status: "scheduled", scheduled_for: 2.days.from_now)
    stub_replies "Hello."
    open_editor
    assert_selector ".top button", text: "Agent"
    [861, 960, 1010, 1011, 1024, 1032, 1040, 1041, 1100, 1180, 1181, 1200, 1240, 1280, 1440].each do |width|
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: 800, deviceScaleFactor: 1, mobile: false)
      wait_until { page.evaluate_script("innerWidth") == width }
      assert_empty js(<<~JS), "at #{width}"
        (() => {
          const all = [...document.querySelectorAll(".top-l > *, .top-c > *, .top-r > *")].map((e) => [e.textContent, e.getBoundingClientRect()]).filter(([, r]) => r.width > 0)
          return all.slice(1).flatMap(([text, r], i) => all[i][1].right > r.left + 0.5 ? [`${all[i][0]} / ${text}`] : []).concat(all.at(-1)[1].right > innerWidth ? ["off the page"] : [])
        })()
      JS
    end
  ensure
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
  end

  test "asking for a change shows it in the email, and one click undoes the turn" do
    was = [@heading, @text].map { |id| @campaign.body_blocks["blocks"].find { |b| b["id"] == id }["props"]["text"] }
    stub_replies aloud("I'll shorten it first.", edit("Wrote a shorter heading", write(@heading, "Blue again"), write(@text, "<p>Two sizes, made here.</p>"))), "The heading is **shorter** now \u2014 and calmer."
    open_editor
    js("E.select(arguments[0])", @heading)
    within(".chat .tags") { assert_text "Heading" }
    fill_in "Message to the agent", with: "Shorter please"
    click_on "Send"

    within ".talk" do
      assert_selector ".you", text: /\AShorter please\z/
      assert_selector ".step", text: "Wrote a shorter heading"
      assert_selector ".says strong", text: "shorter"
      assert_selector ".says", text: "The heading is shorter now, and calmer.", count: 1
      assert_no_text "first"
    end
    wait_until { shown(@heading) == "Blue again" }
    assert_equal "Blue again", js("F.querySelector('.b-#{@heading}').innerText.trim()")
    assert_equal ["Blue again", "<p>Two sizes, made here.</p>"], [saved(@heading), saved(@text)]
    assert_no_selector "dialog[open]"

    click_on "Undo changes"
    assert_equal was, [saved(@heading), saved(@text)]
    assert_no_button "Undo changes"

    # The conversation is still there after a reload.
    page.refresh
    assert_selector ".you", text: "Shorter please"
    assert_selector ".step", text: "Wrote a shorter heading"
    assert_empty errors_in_page
  end

  def id_of(type) = @campaign.body_blocks["blocks"].find { |b| b["type"] == type }["id"]

  # Clicks inside the email, the way a person does.
  def click_in(id, inside, shift: false, right: 8)
    page.execute_script("const E = document.getElementById('email-editor').editor; document.querySelector('.stage').scrollTop += E.canvas.rectOf(arguments[0]).y + E.canvas.frame.getBoundingClientRect().top - 250", id)
    x, y = js("(() => { const f = E.canvas.frame.getBoundingClientRect(), r = E.canvas.node(arguments[0]).querySelector(arguments[1]).getBoundingClientRect(); return [f.x + r.left + arguments[2], f.y + r.top + 10] })()", id, inside, right)
    keys = page.driver.browser.action
    keys.key_down(:shift).perform if shift
    keys.move_to_location(x.round, y.round).click.perform
    keys.key_up(:shift).perform if shift
  end

  # What the model got with a request.
  def sent(nth = -1) = JSON.parse(@campaign.chats.last.messages.where(role: "user").order(:id)[nth].content.split(EmailBlocks::EditorChat::CONTEXT).last)

  test "a click on words keeps the caret there, and the box under them asks in the same conversation" do
    open_editor
    assert_selector ".chat .ideas button", count: 3
    click_in(@heading, "h1")
    assert_selector ".ask-box"
    wait_until { js("E.canvas.text?.isFocused") }
    page.driver.browser.action.send_keys("Now: ").perform
    wait_until { shown(@heading).include?("Now: ") }
    gap = js("(() => { const b = document.querySelector('.ask-box').getBoundingClientRect(), f = E.canvas.frame.getBoundingClientRect(), r = E.canvas.rectOf(arguments[0]); return b.top - (f.top + r.y + r.h) })()", @heading)
    assert_operator gap, :>=, 0, "the box doesn't cover the words"

    # Control J goes to the box, Escape back to the email.
    page.driver.browser.action.key_down(:control).send_keys("j").key_up(:control).perform
    wait_until { js("document.activeElement.id") == "ask-here" }
    saved(@heading)
    stub_replies edit("Wrote a shorter heading", write(@heading, "Blue again")), "Done."
    page.driver.browser.action.send_keys("Shorter", :enter).perform
    within(".chat .talk") { assert_selector ".you", text: "Shorter" }
    assert_selector ".chat .says", text: "Done."
    wait_until { shown(@heading) == "Blue again" }
    assert_equal [@heading], sent["selected_blocks"]
    assert_empty errors_in_page
  end

  test "shift-click asks about more than one part, and each can be taken out again" do
    stub_replies "Fine as they are."
    open_editor
    click_in(@heading, "h1")
    wait_until { js("E.state.selected") == @heading }
    click_in(@text, "p", shift: true, right: 420) # right of the box
    click_in(id_of("button"), "a", shift: true)
    assert_selector ".chat .tags li", count: 3
    click_on "Remove button from the message"
    assert_selector ".chat .tags li", count: 2
    fill_in "Message to the agent", with: "Do these match?"
    within(".chat") { click_on "Send" }
    assert_selector ".chat .says", text: "Fine as they are."
    assert_equal [@heading, @text], sent["selected_blocks"]
    assert_empty errors_in_page
  end

  test "a block the agent took out leaves what the next message is about" do
    open_editor
    js("(E.select(arguments[0]), E.addAbout(arguments[1]), 1)", @heading, @text)
    assert_selector ".chat .tags li", count: 2
    outside_agent("Took out the text", {"op" => "remove", "id" => @text})
    wait_until { shown(@text).nil? }
    assert_selector ".chat .tags li", count: 1
    click_on "Remove heading from the message"
    assert_no_selector ".chat .tags li"
    assert_equal [nil, []], js("[E.state.selected, E.state.also]")
    assert_empty errors_in_page
  end

  test "the subject can be asked about, and undone work is told to the agent" do
    stub_replies tool_call(:emails_edit, label: "Wrote a new subject", revision: EmailBlocks::Autosave.revision(@campaign), ops: [{"op" => "meta", "patch" => {"subject" => "Bowls, again"}}]), "Changed it."
    open_editor
    find_field("Subject", exact: true).click
    find_field("Ask the agent about the subject").set("Shorter").send_keys(:enter)
    wait_until { js("E.doc.meta.subject") == "Bowls, again" }
    assert_equal ["subject", []], sent.values_at("selected_line", "selected_blocks")
    refute sent.key?("undone_by_the_person")

    click_on "Undo changes"
    wait_until { js("E.doc.meta.subject") == "The blue bowls are back" }
    stub_replies "Sure."
    fill_in "Message to the agent", with: "And now?"
    within(".chat") { click_on "Send" }
    assert_selector ".chat .says", text: "Sure."
    assert_equal ["Wrote a new subject"], sent["undone_by_the_person"]
    assert_equal "The blue bowls are back", sent["email"]["subject"]
    assert_empty errors_in_page
  end

  test "undo and redo of the agent's work keep what it hears right" do
    open_editor
    outside_agent("Rewrote the text", write(@text, "<p>From the agent</p>"))
    wait_until { shown(@text) == "<p>From the agent</p>" }
    assert_equal [["Rewrote the text"], [], ["Rewrote the text"]], [js("(E.step('undo'), [...E.agent.undone])"), js("(E.step('redo'), [...E.agent.undone])"), js("(E.restore(0), [...E.agent.undone])")]
  end

  test "the agent can be closed, stays closed, and opens again" do
    open_editor
    click_on "Close the agent"
    assert_no_selector ".chat"
    page.refresh
    wait_until { js("!!E.canvas.host") }
    assert_no_selector ".chat"
    within(".top") { click_on "Agent" }
    assert_field "Message to the agent"
    wait_until { js("document.activeElement.id") == "agent-message" }
  end

  test "someone typing while an agent works keeps their words, and gets the agent's" do
    open_editor
    js("E.select(arguments[0], {text: true})", @heading)
    wait_until { js("E.canvas.text?.isFocused") }
    page.driver.browser.action.send_keys(" and typing").perform
    outside_agent("Rewrote the text", write(@text, "<p>From the agent</p>"), write(@heading, "The agent's heading"))
    page.driver.browser.action.send_keys(" more").perform

    wait_until { shown(@text) == "<p>From the agent</p>" }
    assert js("E.canvas.text?.isFocused"), "the caret stays where it was"
    page.driver.browser.action.send_keys(" still").perform
    wait_until { shown(@heading).end_with?("and typing more still") }
    assert_equal shown(@heading), saved(@heading)
    assert_equal "<p>From the agent</p>", saved(@text)
    assert_no_selector "dialog[open]"
    assert_empty errors_in_page
  end

  test "an agent's edit that the page never heard of is taken in at the next save" do
    open_editor
    js("(E.newer = () => {}, true)")
    outside_agent("Rewrote the text", write(@text, "<p>From the agent</p>"))
    js("E.setMeta('subject', 'Mine')")
    wait_until { shown(@text) == "<p>From the agent</p>" }
    assert_equal ["<p>From the agent</p>", "Mine"], [saved(@text), @campaign.reload.subject]
    assert_no_selector "dialog[open]"
  end

  # The connection comes back before the page has saved: `change` runs while
  # saving is held, then the page looks for what it missed.
  def reconnect_after
    js("(E.autosave.later = () => {}, E.newer = () => {}, true)")
    yield
    js("(delete E.autosave.later, delete E.newer, E.agent.missed(), true)")
  end

  def ruth_writes(id, text)
    ruth = FactoryBot.create(:user, first_name: "Ruth", last_name: "Okafor")
    doc = @campaign.reload.body_blocks.deep_dup
    doc["blocks"].find { |b| b["id"] == id }["props"]["text"] = text
    PaperTrail.request(whodunnit: ruth.id) { @campaign.update!(body_blocks: doc) }
  end

  test "after a lost connection, a colleague's change to the same block is asked about, even with an agent's on top" do
    open_editor
    reconnect_after do
      js("E.edit([{op: 'update', id: arguments[0], props: {text: 'Mine'}}])", @heading)
      ruth_writes(@heading, "Ruth's heading")
      outside_agent("Rewrote the text", write(@text, "<p>From the agent</p>"))
    end

    assert_text "Ruth Okafor changed this email"
    assert_equal "Mine", shown(@heading)
    assert_equal "Ruth's heading", @campaign.reload.body_blocks["blocks"].find { |b| b["id"] == @heading }["props"]["text"]
    click_on "Load the newer version"
    wait_until { shown(@heading) == "Ruth's heading" }
    assert_equal ["Ruth's heading", "<p>From the agent</p>"], [saved(@heading), saved(@text)]
    assert_empty errors_in_page
  end

  test "after a lost connection, a colleague's change to another block comes in under their name" do
    open_editor
    reconnect_after do
      js("E.edit([{op: 'update', id: arguments[0], props: {text: 'Mine'}}])", @heading)
      ruth_writes(@text, "<p>From Ruth</p>")
    end

    assert_text "Updated by Ruth Okafor"
    wait_until { shown(@text) == "<p>From Ruth</p>" }
    assert_equal ["Mine", "<p>From Ruth</p>"], [saved(@heading), saved(@text)]
    assert_no_selector "dialog[open]"
  end

  test "a brand change asks first, and the email shows it after a yes" do
    stub_replies tool_call(:brand_update, colors: {"primary" => "#112233"}), "Your brand is blue."
    open_editor
    fill_in "Message to the agent", with: "Make our brand blue"
    click_on "Send"
    assert_text "Change the brand's colors (primary to #112233)?"
    assert_nil BrandKit.find_by(team: @team)
    click_on "Yes"
    assert_text "Your brand is blue."
    assert_no_text "Change the brand's colors (primary to #112233)?"
    wait_until { js("E.look.colors.primary") == "#112233" }
  end

  test "words that arrive out of order are shown in order" do
    chat = @campaign.chats.create!(team: @team, user: @user, model: RubyLLM::ActiveRecord::Model.first)
    open_editor
    stream = ChatChannel.broadcasting_for(ChatChannel.stream_key(chat))
    wait_until { ActionCable.server.pubsub.send(:subscriber_map).instance_variable_get(:@subscribers).key?(stream) }
    send_event = lambda do |n, **event|
      ActionCable.server.broadcast(stream, {**event, chat_id: chat.id, turn: "a1", n: n})
      sleep 0.1
    end

    send_event.call(1, type: "message_start", message_id: 1, role: "assistant")
    send_event.call(0, type: "turn_start")
    send_event.call(4, type: "chunk", message_id: 1, content_delta: "bowls ")
    send_event.call(2, type: "chunk", message_id: 1, content_delta: "The ")
    send_event.call(3, type: "chunk", message_id: 1, content_delta: "blue ")
    assert_selector ".talk .says", text: /\AThe blue bowls\z/

    send_event.call(7, type: "turn_end", stopped: false, limit: false)
    send_event.call(6, type: "message_end", message_id: 1, content: "The blue bowls are back.")
    send_event.call(5, type: "chunk", message_id: 1, content_delta: "are back.")
    assert_selector ".talk .says", text: /\AThe blue bowls are back\.\z/, count: 1
    assert_button "Send", disabled: :all
    assert_no_button "Stop"
    assert_empty errors_in_page
  end

  test "stop ends a long answer, and the next message works" do
    stub_replies "One two three four five six seven eight nine ten eleven twelve thirteen fourteen", interval: 0.4
    open_editor
    fill_in "Message to the agent", with: "Count"
    click_on "Send"
    assert_selector ".says", text: "One two"
    click_on "Stop"
    assert_selector ".after", text: "Stopped"
    stub_replies "Hello."
    fill_in "Message to the agent", with: "Hi"
    click_on "Send"
    assert_selector ".says", text: "Hello."
    assert_empty errors_in_page
  end

  test "on a phone, the agent opens from the bar and from a block" do
    stub_replies edit("Wrote a new heading", write(@heading, "Blue again")), "Done."
    open_editor(width: 390, height: 844)
    within(".dock-row") { click_on "Agent" }
    assert_field "Message to the agent"
    click_on "Close the agent"
    assert_no_field "Message to the agent"

    # A tap on a button brings its box, which covers neither it nor asks for the keyboard.
    button = id_of("button")
    click_in(button, "a")
    within ".box-sheet" do
      assert_field "Links to"
      assert_field "Ask the agent about the button"
    end
    refute js("['INPUT', 'TEXTAREA'].includes(document.activeElement.tagName)")
    wait_until { js("E.canvas.rectOf(arguments[0]).y + E.canvas.rectOf(arguments[0]).h + E.canvas.frame.getBoundingClientRect().top <= document.querySelector('.box-sheet').getBoundingClientRect().top", button) }

    js("E.select(arguments[0])", @heading)
    within(".dock") { click_on "Edit" }
    find_field("Ask the agent about the heading").set("Shorter").send_keys(:enter)
    assert_selector ".chat .says", text: "Done."
    wait_until { shown(@heading) == "Blue again" }
    assert_equal 0, js("document.documentElement.scrollWidth - innerWidth")
  end

  test "the panel says when the AI runs low, and at the limit the box is off and the editor isn't" do
    limits per_team: "2"
    used 1.7
    AI::Allowance.new(@team).settle
    open_editor
    assert_selector ".compose [role=status]", text: /About \d+ AI requests? left this month\. More on \w+ 1\./
    assert_no_link "Get more"

    used 0.5
    find("#agent-message").set("Make it calmer\n")
    assert_selector ".compose [role=status]", text: "used this month"
    assert_no_selector ".compose .problem"
    assert_equal "Make it calmer", find("#agent-message:disabled").value
    js("(E.select(arguments[0]), 1)", @heading)
    assert_no_selector ".ask-line"
    js("(E.edit([{op: 'update', id: arguments[0], props: {text: 'By hand'}}], {label: 'x'}), 1)", @heading)
    wait_until { @campaign.reload.body_blocks.to_json.include?("By hand") }

    AI::Allowance.new(@team).add(5, reference: "stripe:pi_1")
    open_editor
    assert_selector "#agent-message"
    assert_no_selector ".compose [role=status]"
  end

  test "the main chat's box is off at the limit" do
    limits per_team: "2"
    used 1.99
    chat = @team.chats.create!(user: @user, model: @model)
    visit account_chat_path(chat)
    box = find("textarea[placeholder^='Message']")
    used 1
    sleep 0.5
    box.set("Hello")
    box.find(:xpath, "ancestor::form").click_button("Send")
    assert_selector "[data-ai-out]", text: "Your team has used this month's AI."
    assert_selector "textarea[placeholder^='Message']:disabled"
  end
end
