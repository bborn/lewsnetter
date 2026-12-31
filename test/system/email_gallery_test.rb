require "application_system_test_case"

class EmailGalleryTest < ApplicationSystemTestCase
  setup do
    @user = create(:onboarded_user, first_name: "Ruth", last_name: "Bee")
    @team = @user.current_team
    @team.update!(email_builder_enabled: true, name: "Big Tomato")
    @team.create_brand_kit!(look: JSON.parse(file_fixture("email_blocks/brands.json").read)["loud"])
    @team.campaigns.create!(subject: "Bowls are back", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read))
    login_as(@user, scope: :user)
    Capybara.enable_aria_label = true
  end

  teardown { Capybara.enable_aria_label = false }

  test "picking a template opens it in the editor, on a computer and a phone" do
    [[1280, 900], [390, 844]].each do |width, height|
      page.current_window.resize_to(width, height)
      visit new_editor_account_team_campaigns_path(@team, purpose: "event")
      assert_selector "iframe[title='Festival weekend']"
      fits = "document.documentElement.scrollWidth <= window.innerWidth"
      assert page.evaluate_script(fits), "wider than #{width}"
      box, frame = page.evaluate_script("(() => { const f = document.querySelector('iframe'); return [f.parentElement.clientWidth, f.getBoundingClientRect().width] })()")
      assert_in_delta box, frame, 1
      top = page.evaluate_script("document.querySelector('iframe').getBoundingClientRect().top")
      assert_operator top, :<, height * 0.5, "the first template starts too far down at #{width}"
    end
    visit new_editor_account_team_campaigns_path(@team, purpose: "event")
    click_link "Preview Festival weekend"
    assert_selector "iframe", count: 2
    assert_button "Use template"
    page.current_window.resize_to(1280, 900)
    # Each frame grows to show the whole email.
    grown = "[...document.querySelectorAll('iframe')].every((f) => f.contentDocument.body && f.contentDocument.body.scrollHeight > 800 && Math.abs(f.parentElement.clientHeight - f.getBoundingClientRect().height) < 3 && f.parentElement.clientHeight > 700)"
    Timeout.timeout(10) { sleep 0.1 until page.evaluate_script(grown) }
    click_button "Use template"
    assert_current_path %r{/editor\z}
    assert_field with: EmailBlocks::Library.find("festival").subject
  end
end
