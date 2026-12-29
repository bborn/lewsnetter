require "application_system_test_case"

# Several rules compete for a button's colours: the framework's, ours, the
# link colours in dark mode and an install's own. These read what Chrome ends
# up with, at rest and under the mouse.
class ButtonColorTest < ApplicationSystemTestCase
  THEME = <<~CSS
    :root { --brand-button: #1D4ED8; --brand-button-hover: #1E40AF; --brand-button-label: #FFFFFF; }
    .dark { --brand-button: #93C5FD; --brand-button-hover: #BFDBFE; --brand-button-label: #0F172A; }
  CSS

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    @campaign = @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Hello")
    login_as(@user, scope: :user)
  end

  teardown do
    ENV.delete("BRAND_STYLESHEET")
    page.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [])
  end

  %w[light dark].each do |scheme|
    test "every orange button can be read and stands out in #{scheme} mode" do
      buttons.each do |name, (path, selector)|
        visit path
        use_scheme(scheme)
        # Hovering scrolls to the button, which would look like it moved.
        scroll_to find(selector), align: :center
        rest = look(selector)
        find(selector).hover
        hovered = look(selector)

        {"at rest" => rest, "hovered" => hovered}.each do |state, look|
          assert_operator contrast(look["label"], look["fill"]), :>=, 4.5, "#{name}'s label #{state}"
          visible = look["behind"].map { |back| [look["fill"], look["edge"]].compact.map { |color| contrast(color, back) }.max }.min
          assert_operator visible, :>=, 3, "#{name} #{state} against what is behind it"
        end
        assert_not_equal rest["fill"], hovered["fill"], name
        assert_equal rest["label"], hovered["label"], name
        assert_equal rest["box"], hovered["box"], "#{name} moves"
      end
    end

    test "the button that picks a file can be read in #{scheme} mode" do
      visit new_account_team_subscribers_import_path(@team)
      use_scheme(scheme)
      look = look("input[type=file]", "::file-selector-button")
      assert_operator contrast(look["label"], look["fill"]), :>=, 4.5
      assert_operator [look["fill"], look["edge"]].compact.map { |color| contrast(color, look["own"]) }.max, :>=, 3
    end

    test "an install's own button colours win in #{scheme} mode, with no orange edge" do
      fill, hover, label = (scheme == "dark") ? [[147, 197, 253], [191, 219, 254], [15, 23, 42]] : [[29, 78, 216], [30, 64, 175], [255, 255, 255]]
      themed do
        buttons.each do |name, (path, selector)|
          visit path
          use_scheme(scheme)
          assert_equal [fill, label], look(selector).values_at("fill", "label"), name
          find(selector).hover
          hovered = look(selector)
          assert_equal [hover, label], hovered.values_at("fill", "label"), "#{name} hovered"
          assert_includes [nil, hover], hovered["edge"], "#{name}'s edge"
        end
      end
    end

    test "small grey labels can be read in #{scheme} mode" do
      visit account_team_path(@team)
      use_scheme(scheme)
      ["Audience", "subscribed · not bounced", "Subject"].each do |text|
        # Only in the page: a wide window also has "Audience" in its menu.
        look = look(find("main div, main th", text: /\A#{text}\z/i))
        look["behind"].each { |back| assert_operator contrast(look["label"], back), :>=, 4.5, text }
      end
      visit new_account_team_campaign_path(@team)
      use_scheme(scheme)
      page_name = look("nav > .breadcrumb > li:last-child span")
      assert_operator contrast(page_name["label"], page_name["behind"].first), :>=, 4.5, "breadcrumb"
    end

    test "the error pages can be read in #{scheme} mode" do
      logout
      page.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [{name: "prefers-color-scheme", value: scheme}])
      %w[404 422 500].each do |code|
        visit "/#{code}.html"
        without_transitions
        2.times do
          button = look("a.button")
          assert_operator contrast(button["label"], button["fill"]), :>=, 4.5, "#{code} button"
          assert_operator [button["fill"], button["shadow"]].compact.map { |color| contrast(color, button["behind"].first) }.max, :>=, 3, code
          find("a.button").hover
        end
        [".eyebrow", "footer"].each do |selector|
          text = look(selector)
          assert_operator contrast(text["label"], text["behind"].first), :>=, 4.5, "#{code} #{selector}"
        end
      end
    end
  end

  private

  def buttons
    {
      "Get started, a link on a tinted card" => [account_team_path(@team), "a.button[href$='email_sending/setup']"],
      "Update Campaign" => [edit_account_campaign_path(@campaign), ".campaign-edit-actions input.button"],
      "Send" => [account_campaign_path(@campaign), ".campaign-show-hero .btn-editorial--primary"],
      "New sequence, a link" => [account_team_sequences_path(@team), "header a.button[href$='sequences/new']"],
      "Create sequence" => [new_account_team_sequence_path(@team), "form input.button"],
      "Add to list" => [account_team_suppressions_path(@team), "form input.button"]
    }
  end

  def use_scheme(scheme)
    page.execute_script("window.colorScheme.preference = arguments[0]", scheme)
    without_transitions
  end

  def without_transitions
    page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>*{transition:none!important}</style>')")
  end

  # The colours of an element as [r, g, b], or nil where there is none, and of
  # everything a gradient or see-through colour behind it can come out as.
  def look(element, part = nil)
    element = find(element) if element.is_a?(String)
    page.evaluate_script(<<~JS, element, part)
      ((element, part) => {
        const parse = (text) => (text.match(/rgba?\\([^)]*\\)/g) || []).map((color) => color.match(/[\\d.]+/g).map(Number))
        const solid = ([r, g, b, a = 1] = [0, 0, 0, 0]) => a === 1 ? [r, g, b] : null
        const over = ([r, g, b, a = 1], back) => [r, g, b].map((value, i) => value * a + back[i] * (1 - a))
        const colors = (node) => {
          if (!node) return [[255, 255, 255]]
          const {backgroundImage, backgroundColor} = getComputedStyle(node), [fill] = parse(backgroundColor)
          const base = solid(fill) ? [solid(fill)] : colors(node.parentElement).map((back) => over(fill, back))
          const stops = parse(backgroundImage)
          return stops.length ? stops.flatMap((stop) => base.map((back) => over(stop, back))) : base
        }
        const style = getComputedStyle(element, part), {x, y, width, height} = element.getBoundingClientRect()
        return {
          label: solid(parse(style.color)[0]), fill: solid(parse(style.backgroundColor)[0]), edge: solid(parse(style.borderTopColor)[0]),
          shadow: solid(parse(style.boxShadow)[0]), own: colors(element)[0], behind: colors(element.parentElement),
          box: [x, y, width, height].map(Math.round)
        }
      })(arguments[0], arguments[1])
    JS
  end

  def contrast(one, other)
    low, high = [one, other].map { |color|
      r, g, b = color.map { |value| ((value /= 255.0) <= 0.04045) ? value / 12.92 : ((value + 0.055) / 1.055)**2.4 }
      0.2126 * r + 0.7152 * g + 0.0722 * b
    }.sort
    (high + 0.05) / (low + 0.05)
  end

  def themed
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.write("#{dir}/theme.css", THEME)
      ENV["BRAND_STYLESHEET"] = "/#{File.basename(dir)}/theme.css"
      yield
    end
  end
end
