require "application_system_test_case"
require "support/scripted_agent"

# The agent and a person in the same email, in a real browser. The model's
# replies are scripted. Everything else is the real thing, sockets included.
class EmailEditorAgentTest < ApplicationSystemTestCase
  include ScriptedAgent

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

  def errors_in_page = page.driver.browser.logs.get(:browser).select { |e| e.level == "SEVERE" }.map(&:message).grep_v(/Failed to load resource/)

  test "asking for a change shows it in the email, and one click undoes the turn" do
    was = [@heading, @text].map { |id| @campaign.body_blocks["blocks"].find { |b| b["id"] == id }["props"]["text"] }
    stub_replies edit("Wrote a shorter heading", write(@heading, "Blue again"), write(@text, "<p>Two sizes, made here.</p>")), "The heading is **shorter** now."
    open_editor
    js("E.select(arguments[0])", @heading)
    assert_text "About the heading"
    fill_in "Message to the agent", with: "Shorter please"
    click_on "Send"

    within ".talk" do
      assert_selector ".you", text: /\AShorter please\z/
      assert_selector ".step", text: "Wrote a shorter heading"
      assert_selector ".says strong", text: "shorter"
    end
    wait_until { shown(@heading) == "Blue again" }
    assert_equal "Blue again", js("F.querySelector('.b-#{@heading}').innerText.trim()")
    assert_equal ["Blue again", "<p>Two sizes, made here.</p>"], [saved(@heading), saved(@text)]
    assert_no_selector "dialog[open]"

    click_on "Undo these changes"
    assert_equal was, [saved(@heading), saved(@text)]
    assert_no_button "Undo these changes"

    # The conversation is still there after a reload.
    page.refresh
    assert_selector ".you", text: "Shorter please"
    assert_selector ".step", text: "Wrote a shorter heading"
    assert_empty errors_in_page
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

    assert_text "Ruth Okafor changed this email somewhere else. The changes are in."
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
    click_on "Yes, do it"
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
    click_on "Done"
    assert_no_field "Message to the agent"
    js("E.select(arguments[0])", @heading)
    within(".dock") { click_on "Ask agent" }
    fill_in "Message to the agent", with: "Shorter"
    click_on "Send"
    assert_selector ".says", text: "Done."
    wait_until { shown(@heading) == "Blue again" }
    assert_equal 0, js("document.documentElement.scrollWidth - innerWidth")
  end
end
