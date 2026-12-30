require "application_system_test_case"
require "support/swaps_methods"

# Reads the colours the browser ends up with, because these broke in ways the
# views don't show: a panel from the framework behind our own menu items, and
# a CSS rule that outranked the dark one.
class TextContrastTest < ApplicationSystemTestCase
  include SwapsMethods

  # The contrast of each text and icon in an element with what is behind it,
  # as [text, ratio]. Over a gradient, the worst of its colours.
  CONTRASTS = <<~JS
    const [selector] = arguments
    const parse = (color) => { const [r, g, b, a = 1] = color.match(/[\\d.]+/g).map(Number); return {rgb: [r, g, b], a} }
    const luminance = ({rgb}) => {
      const [r, g, b] = rgb.map((v) => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)
      return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    const ratio = (one, other) => {
      const [low, high] = [luminance(one), luminance(other)].sort((a, b) => a - b)
      return (high + 0.05) / (low + 0.05)
    }
    const behind = (element) => {
      for (; element; element = element.parentElement) {
        const {backgroundImage, backgroundColor} = getComputedStyle(element)
        const colors = [...(backgroundImage.match(/rgba?\\([^)]*\\)/g) || []), backgroundColor].map(parse).filter((c) => c.a === 1)
        if (colors.length) return colors
      }
      return [parse("rgb(255, 255, 255)")]
    }
    const found = []
    const measure = (name, element) => {
      const color = parse(getComputedStyle(element).color)
      found.push([name, Math.min(...behind(element).map((back) => ratio(color, back)))])
    }
    for (const root of document.querySelectorAll(selector)) {
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT)
      while (walker.nextNode()) {
        const element = walker.currentNode.parentElement, text = walker.currentNode.textContent.trim()
        if (!text || element.getBoundingClientRect().width < 2 || getComputedStyle(element).visibility !== "visible") continue
        measure(text, element)
      }
      for (const icon of root.querySelectorAll("svg")) {
        if (getComputedStyle(icon).visibility === "visible") measure("icon", icon)
      }
    }
    return found
  JS

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    login_as(@user, scope: :user)
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  %w[light dark].each do |scheme|
    test "the phone menu can be read in #{scheme} mode" do
      page.current_window.resize_to(500, 1200)
      visit account_team_path(@team)
      use_scheme(scheme)
      open_mobile_menu
      within("#mobile-menu-backdrop") { assert_text "Logout" }

      assert_readable "#mobile-menu-backdrop", includes: ["Dashboard", "Campaigns", "Audience", "Your Account", "Logout", "icon"]
      within("#mobile-menu-backdrop") { find("a", text: "Dashboard").hover }
      assert_readable "#mobile-menu-backdrop a:hover", includes: ["Dashboard"]
    end

    test "(optional) can be read on every form in #{scheme} mode" do
      @team.update!(sequences_enabled: true)
      sequence = @team.sequences.create!(name: "Welcome", trigger_event_name: "signed_up")
      [
        new_account_team_subscriber_path(@team),
        new_account_team_sequence_path(@team),
        new_account_sequence_sequence_step_path(sequence),
        account_team_suppressions_path(@team)
      ].each do |path|
        visit path
        use_scheme(scheme)
        assert_readable "label span:not(.text-red-500), legend span", includes: ["(optional)"]
      end
    end

    test "the sending setup says why it wants a postal address in #{scheme} mode" do
      Team::SesConfiguration.create!(team: @team, encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret", region: "us-east-1", status: "verified")
      visit account_team_setup_email_sending_path(@team)
      use_scheme(scheme)
      assert_readable "label", includes: ["Company postal address"]
      assert_readable "#postal_address_help", includes: [find("#postal_address_help").text]
    end

    test "the campaign editor's labels can be read in #{scheme} mode" do
      campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Hello")
      visit edit_account_campaign_path(campaign)
      use_scheme(scheme)

      assert_readable "label", includes: ["Subject", "Segment", "Sender address", "Format", "Scheduled for"]
      # Without this the browser draws a black calendar icon on the dark field.
      icon_scheme = page.evaluate_script("getComputedStyle(document.querySelector('input[type=datetime-local]')).colorScheme")
      assert_equal (scheme == "dark") ? "dark" : "normal", icon_scheme
    end

    test "the Markdown box can be read in #{scheme} mode, and its preview shows the email" do
      campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: <<~MARKDOWN)
        # Holiday hours

        See [the shop](/hours).

        > A quote

        <a class="big">Visit</a>
      MARKDOWN
      visit edit_account_campaign_path(campaign)
      use_scheme(scheme)

      box, card = [".CodeMirror", ".campaign-edit-section:has(.CodeMirror)"].map { |css| style(css, "backgroundColor") }
      assert_equal card, box
      assert_equal style(".campaign-edit-input, .campaign-edit-select", "color"), style(".CodeMirror", "color")
      assert_equal style(".CodeMirror", "color"), style(".editor-toolbar button", "color")
      assert_readable ".CodeMirror-code", includes: ["Holiday hours", "the shop", "/hours", "A quote", "a", "class", "Visit"]

      find(".editor-toolbar .preview").click
      assert_selector ".editor-preview-active h1", text: "Holiday hours"
      assert_equal "rgb(250, 250, 250)", style(".editor-preview-active", "backgroundColor")
      assert_readable ".editor-preview-active", includes: ["Holiday hours", "the shop", "Visit"]
    end

    test "Draft with AI is a secondary button in #{scheme} mode" do
      campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Hello")
      keyed = Llm::Configuration.new(credentials: {}, env: {"ANTHROPIC_API_KEY" => "test-key"})
      swapping(Llm::Configuration, :current, -> { keyed }) do
        [edit_account_campaign_path(campaign), new_account_team_campaign_path(@team)].each do |path|
          visit path
          use_scheme(scheme)
          draft = find("button", text: "Draft with AI", visible: true)
          assert_includes draft[:class].split, "button-secondary"
          assert_selector "input.button[type=submit], button.button[type=submit]", count: 1
          assert_readable ".campaign-edit-section--drafter button", includes: ["Draft with AI →"]
        end
      end
    end
  end

  private

  def use_scheme(scheme)
    page.execute_script("window.colorScheme.preference = arguments[0]", scheme)
    # Colours fade in, so a reading taken too soon is of neither mode.
    page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>*{transition:none!important}</style>')")
  end

  def style(selector, property)
    page.evaluate_script("getComputedStyle(document.querySelector(arguments[0]))[arguments[1]]", selector, property)
  end

  def assert_readable(selector, includes:)
    contrasts = page.execute_script("return (function() { #{CONTRASTS} })(arguments[0])", selector)
    texts = contrasts.map(&:first)
    assert_empty includes.reject { |text| texts.any? { |t| t.casecmp?(text) } }, "not found in #{texts}"
    assert_empty contrasts.select { |_, ratio| ratio < 4.5 }, "under 4.5:1"
  end
end
