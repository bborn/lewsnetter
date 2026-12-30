require "application_system_test_case"
require "support/swaps_methods"

# The brand kit page in a real browser.
class BrandKitSystemTest < ApplicationSystemTestCase
  include SwapsMethods

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.update!(name: "Harbor Coffee", email_builder_enabled: true)
    login_as(@user, scope: :user)
    Capybara.enable_aria_label = true
  end

  teardown { Capybara.enable_aria_label = false }

  def open_brand(width: 1440, height: 900)
    page.current_window.resize_to(width, height)
    visit account_team_brand_path(@team)
    wait_until { shot("h1") }
  end

  def wait_until(seconds = 10)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until (value = yield)
      flunk "Waited #{seconds} seconds at #{caller(1..1).first}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > limit
      sleep 0.05
    end
    value
  end

  # What a selector's first match looks like in the nth sample email.
  def shot(selector, property = nil, nth: 0)
    page.evaluate_script("(() => { const f = document.querySelectorAll('.brand-shot')[#{nth}]?.contentDocument, el = f?.querySelector(arguments[0]); return el && (arguments[1] ? f.defaultView.getComputedStyle(el)[arguments[1]] : el.outerHTML) }).apply(null, arguments)", selector, property)
  end

  def upload(label, name, type: "image/png")
    data = Base64.strict_encode64(name.is_a?(Pathname) ? name.binread : name)
    page.execute_script(<<~JS, "Upload #{label}", data, type)
      const [label, data, type] = arguments, input = document.querySelector(`input[aria-label="${label}"]`), files = new DataTransfer()
      files.items.add(new File([Uint8Array.from(atob(data), (c) => c.charCodeAt(0))], "logo", {type}))
      input.files = files.files; input.dispatchEvent(new Event("change", {bubbles: true}))
    JS
  end

  # A dark wordmark with empty space all around it.
  WORDMARK = <<~SVG
    <svg xmlns="http://www.w3.org/2000/svg" width="400" height="300"><rect x="100" y="120" width="200" height="50" fill="#0b1f3a"/></svg>
  SVG

  def save
    click_on "Save"
    assert_selector ".save", text: "Saved", exact_text: true
    @team.reload.brand_kit
  end

  def errors_in_page = page.driver.browser.logs.get(:browser).select { |e| e.level == "SEVERE" }.map(&:message).grep_v(/Failed to load resource/)

  test "changing the look shows at once in light and dark, and is saved for every email" do
    open_brand
    assert_match "Harbor Coffee", shot("body")
    assert_button "Save", disabled: true

    fill_in "Name", with: "Northlight"
    fill_in "Primary, as a hex value", with: "#1D4ED8\t"
    select "Georgia", from: "Heading font"
    assert_equal "700", shot("h1", "fontWeight")
    click_on "Regular headings"
    click_on "Square"

    wait_until { shot("h1", "fontWeight") == "400" }
    wait_until { shot(".btn td", "backgroundColor") == "rgb(29, 78, 216)" }
    wait_until { shot(".btn td", "backgroundColor", nth: 1) == "rgb(29, 78, 216)" }
    assert_match "Georgia", shot("h1", "fontFamily")
    assert_match "Northlight", shot("body")
    assert_nil @team.reload.brand_kit

    kit = save
    assert_equal ["Northlight", "#1d4ed8", {"heading" => "Georgia"}, {"radius" => 0}, 400], [kit.name, kit.look.dig("colors", "primary"), kit.look["fonts"], kit.look["button"], kit.look["headingWeight"]]

    campaign = @team.campaigns.create!(subject: "Hi", body_blocks: EmailBlocks.starter)
    assert_includes EmailBlocks.compile(campaign).html, "#1d4ed8"
    assert_empty errors_in_page
  end

  test "a font of ours shows in the samples, as Gmail shows it too" do
    open_brand
    select "Gloock", from: "Heading font"
    wait_until { shot("h1", "fontFamily").start_with?("Gloock") }
    assert_text "Apple Mail shows Gloock. Gmail and Outlook show Georgia."
    within("[aria-label='Fonts as in']") { click_on "Gmail" }
    wait_until { shot("h1", "fontFamily").start_with?("Georgia") }
    assert_equal({"heading" => "Gloock"}, save.look["fonts"])
    assert_empty errors_in_page
  end

  test "an SVG logo is cut to size, turned into a PNG, and gets a white twin for dark mode" do
    open_brand
    upload "logo", WORDMARK, type: "image/svg+xml"
    assert_text "Your logo is dark"
    click_on "Make a white one"
    assert_no_text "Your logo is dark"
    kit = save

    assert_equal ["dark", 160], [kit.logo_tone, kit.logo_width]
    day, night = @team.email_images.order(:id).map { |image| image.file.blob }
    assert_equal ["image/png", "image/png"], [day.content_type, night.content_type]
    # 200 of the 400 wide picture, drawn at twice its size.
    size = ->(blob) { blob.download[16, 8].unpack("N2") }
    assert_equal [[400, 100], [400, 100]], [size.call(day), size.call(night)]
    assert_equal [kit.logo_url, kit.logo_dark_url], @team.email_images.order(:id).map(&:public_url)
    assert_equal "inline-block", shot("img.lg-night", "display", nth: 1)
    assert_equal "none", shot("img.lg-night", "display")
  end

  test "a file that isn't a picture is refused in words, and nothing changes" do
    open_brand
    upload "logo", "hello", type: "image/png"
    assert_text "This browser can’t read that picture."
    assert_button "Save", disabled: true
  end

  test "two people changing the brand are both asked" do
    open_brand
    fill_in "Name", with: "Mine"
    @team.create_brand_kit!(name: "Theirs")

    click_on "Save"
    assert_text "Someone saved your brand since you opened it"
    click_on "Load theirs"
    assert_field "Name", with: "Theirs"

    fill_in "Name", with: "Mine again"
    @team.brand_kit.update!(name: "Theirs again")
    click_on "Save"
    click_on "Keep mine"
    assert_selector ".save", text: "Saved", exact_text: true
    assert_equal "Mine again", @team.reload.brand_kit.name
  end

  test "undoing the changes goes back to what is saved" do
    @team.create_brand_kit!(name: "Northlight", look: {"colors" => {"primary" => "#7c2d12"}})
    open_brand
    fill_in "Primary, as a hex value", with: "nonsense\t"
    assert_field "Primary, as a hex value", with: "#7c2d12"
    click_on "Pill"
    click_on "Undo changes"
    assert_button "Save", disabled: true
    wait_until { shot(".btn td", "borderRadius") == "6px" }
  end

  test "on a phone everything fits and one email shows at a time" do
    open_brand(width: 390, height: 844)
    assert_selector ".brand-shot", count: 1
    assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth")
    click_on "Dark"
    wait_until { shot("body", "backgroundColor") == "rgb(15, 15, 17)" }
    fill_in "Name", with: "Northlight"
    save
  end

  test "a website fills in the page, and nothing is saved until Save" do
    found = {"name" => "Northlight Pottery", "colors" => {"primary" => "#1d4ed8", "accent" => "#ea580c", "ink" => "#1c1917"}, "fonts" => {"heading" => "Georgia", "body" => "Helvetica"}, "site_fonts" => {"heading" => "Playfair Display", "body" => "Nunito"},
             "radius" => 8, "logos" => ["data:image/png;base64,bm8=", "data:image/svg+xml;base64,#{Base64.strict_encode64(WORDMARK)}"]}
    swapping(ReadBrandJob, :perform_later, ->(reading) { reading.update!(status: "done", result: found) }) do
      open_brand
      fill_in "Start from your website", with: "northlight.example"
      click_on "Read it"
      assert_text "Your site uses Playfair Display."
      assert_no_text "Your site uses Playfair Display and"
    end
    assert_field "Name", with: "Northlight Pottery"
    assert_field "Primary, as a hex value", with: "#1d4ed8"
    # The first picture can't be opened, so the second is the logo.
    assert_button "Make a white one"
    wait_until { shot("h1", "fontFamily").include?("Georgia") }
    assert_nil @team.reload.brand_kit

    kit = save
    assert_equal ["Northlight Pottery", "dark", 8, {"heading" => "Georgia", "body" => "Nunito"}], [kit.name, kit.logo_tone, kit.look.dig("button", "radius"), kit.look["fonts"]]
    assert_equal %w[accent ink primary], kit.look["darkFill"].keys.sort
  end

  test "a website that can't be read says so, and the page stays as it was" do
    swapping(ReadBrandJob, :perform_later, ->(reading) { reading.update!(status: "failed") }) do
      open_brand
      fill_in "Start from your website", with: "northlight.example"
      click_on "Read it"
      assert_text "We couldn’t read that website."
      assert_button "Save", disabled: true
    end
  end
end
