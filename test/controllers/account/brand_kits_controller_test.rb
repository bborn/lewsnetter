require "test_helper"
require "support/swaps_methods"

class Account::BrandKitsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include SwapsMethods

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
  end

  # Made up as it runs, so an error page that quotes this file can't hold it.
  def secret = @secret ||= "Kit #{SecureRandom.hex}"

  def page_data = JSON.parse(css_select("#brand-kit-data").first.text)

  def save(team = @team, **params) = patch(account_team_brand_url(team), params: params, as: :json)

  def upload(team = @team) = post(picture_account_team_brand_url(team), params: {file: fixture_file_upload("test-logo.png", "image/png")})

  test "the page opens before there is a kit, and with the saved one after" do
    get account_team_brand_url(@team)
    assert_response :success
    assert_nil page_data["kit"]["lock_version"]
    assert_equal({}, page_data["kit"]["look"])

    save(name: "Northlight", look: {colors: {primary: "#7c2d12"}}, lock_version: nil)
    assert_response :success
    get account_team_brand_url(@team)
    assert_equal ["Northlight", {"colors" => {"primary" => "#7c2d12"}}, 0], page_data["kit"].values_at("name", "look", "lock_version")
  end

  test "a save while the rules can't be checked says to try again, and nothing changes" do
    swapping(EmailBlocks::Compiler, :call, ->(*, **) { raise EmailBlocks::Worker::Unavailable }) do
      save(name: "Northlight", look: {colors: {primary: "#7c2d12"}}, lock_version: nil)
    end
    assert_response :unprocessable_entity
    assert_equal ["Look couldn't be checked just now. Try again in a minute."], response.parsed_body["errors"]
    assert_nil BrandKit.find_by(team: @team)
  end

  test "says how many scheduled emails a change reaches" do
    @team.campaigns.create!(subject: "Soon", body_blocks: EmailBlocks.starter).update_columns(status: "scheduled")
    @team.campaigns.create!(subject: "Markdown", body_markdown: "Hi").update_columns(status: "scheduled")

    get account_team_brand_url(@team)
    assert_equal 1, page_data["scheduled"]
  end

  test "a save from an old page changes nothing and hands over the newer kit" do
    save(name: "First", lock_version: nil)
    save(name: "Second", lock_version: 0)
    assert_response :success

    [nil, 0].each do |old|
      save(name: "Late", lock_version: old)
      assert_response :conflict
      assert_equal ["Second", 1], response.parsed_body["kit"].values_at("name", "lock_version")
    end
    assert_equal "Second", @team.reload.brand_kit.name
  end

  test "a refused kit says why and saves nothing" do
    save(look: {colors: {primary: "red"}}, lock_version: nil)
    assert_response :unprocessable_entity
    assert_match(/must be a hex color/, response.parsed_body["errors"].first)
    assert_nil @team.reload.brand_kit
  end

  test "clearing the logo and the look works" do
    @team.create_brand_kit!(name: "Northlight", logo_url: "https://a.example/x.png", look: {"button" => {"radius" => 0}})
    save(name: "", logo_url: nil, look: {}, lock_version: 0)

    assert_response :success
    assert_equal [nil, nil, {}], @team.reload.brand_kit.attributes.values_at("name", "logo_url", "look")
  end

  test "a picture gets a permanent address" do
    assert_difference("@team.email_images.count", 1) { upload }
    assert_match %r{\Ahttps://.+/e/}, response.parsed_body["url"]
  end

  # Every way in, by someone who may not. A refused request also signs them out.
  def assert_shut_out(team, status, save: status, picture: status)
    {open: -> { get account_team_brand_url(team) }, save: -> { save(team, name: "Taken over") }, picture: -> { upload(team) }}.each do |name, request|
      sign_in @user
      assert_no_difference(["BrandKit.count", "EmailImage.count"], name) { request.call }
      assert_equal({open: status, save: save, picture: picture}[name], response.status, name)
      refute_includes response.body, secret, name
    end
  end

  test "everything 404s while the team's switch is off and it has no block email" do
    @team.update!(email_builder_enabled: false)
    assert_shut_out(@team, 404)

    @team.campaigns.create!(subject: "Bowls", body_blocks: EmailBlocks.starter)
    sign_in @user
    get account_team_brand_url(@team)
    assert_response :ok, "it has an email that uses the brand"
  end

  test "another team's brand can't be opened or changed" do
    other = FactoryBot.create(:onboarded_user).current_team
    other.update!(email_builder_enabled: true)
    other.create_brand_kit!(name: secret)
    assert_shut_out(other, 404)
    assert_equal secret, other.reload.brand_kit.name
  end

  test "a member who can only read can't open or change it" do
    @team.create_brand_kit!(name: secret)
    FactoryBot.create(:membership, team: @team, user: FactoryBot.create(:onboarded_user), role_ids: ["admin"])
    @team.memberships.find_by!(user: @user).update!(role_ids: [])
    assert_shut_out(@team, 302, save: 406)
    assert_equal secret, @team.reload.brand_kit.name
  end

  test "the menu shows it only to teams with the switch" do
    get account_team_campaigns_url(@team)
    assert_select "a[href=?]", account_team_brand_path(@team)
    @team.update!(email_builder_enabled: false)
    get account_team_campaigns_url(@team)
    assert_select "a[href=?]", account_team_brand_path(@team), false
  end
end
