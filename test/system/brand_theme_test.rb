require "application_system_test_case"

# Most of a theme is variables in CSS, so only a browser can say what they do
# to a page.
class BrandThemeTest < ApplicationSystemTestCase
  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    @team.campaigns.create!(subject: "Winter reading list", body_markdown: "Hello")
    login_as(@user, scope: :user)
  end

  teardown { ENV.delete("BRAND_STYLESHEET") }

  test "headings, small labels and campaign names on the home screen follow the stylesheet" do
    visit account_team_path(@team)
    assert_equal ["500", "400"], [weight("th", "Subject"), weight("a", "View all")]
    assert_equal "rgb(24, 24, 27)", color("a", "Winter reading list")

    # A theme with no link colour of its own leaves the names black.
    themed("--brand-label-weight: 700") do
      assert_equal ["700", "700"], [weight("th", "Subject"), weight("a", "View all")]
      assert_equal "rgb(24, 24, 27)", color("a", "Winter reading list")
    end

    themed("--brand-link: #1D4ED8; --brand-text: #0F172A") do
      assert_equal ["500", "400"], [weight("th", "Subject"), weight("a", "View all")]
      assert_equal "rgb(29, 78, 216)", color("a", "Winter reading list")
      dark
      assert_equal "rgb(29, 78, 216)", color("a", "Winter reading list")
    end
  end

  private

  def themed(variables)
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.write("#{dir}/theme.css", ":root { #{variables} }")
      ENV["BRAND_STYLESHEET"] = "/#{File.basename(dir)}/theme.css"
      visit account_team_path(@team)
      yield
    end
  end

  def dark
    page.execute_script("window.colorScheme.preference = 'dark'")
    page.execute_script("document.head.insertAdjacentHTML('beforeend', '<style>*{transition:none!important}</style>')")
  end

  # Capitals come from CSS, so the text on screen may be in either case.
  def element(tag, text) = find(tag, text: /\A#{text}\z/i)

  def weight(tag, text) = page.evaluate_script("getComputedStyle(arguments[0]).fontWeight", element(tag, text))

  def color(tag, text) = page.evaluate_script("getComputedStyle(arguments[0]).color", element(tag, text))
end
