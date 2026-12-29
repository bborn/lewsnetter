require "test_helper"

class BrandKitTest < ActiveSupport::TestCase
  setup do
    @team = FactoryBot.create(:onboarded_user).current_team
    @kit = BrandKit.new(team: @team)
    @campaign = @team.campaigns.new(subject: "Hi", body_blocks: EmailBlocks.starter)
  end

  def html = EmailBlocks.compile(@campaign.tap { |campaign| campaign.team.reload }).html

  test "every block email of the team takes its look, and nothing else changes" do
    plain = html
    @kit.update!(name: "Northlight", look: {"colors" => {"primary" => "#7c2d12"}, "button" => {"radius" => 0}}, logo_url: "https://a.example/logo.png", logo_width: 180)

    assert_includes html, "#7c2d12"
    assert_match(/<img src="https:\/\/a\.example\/logo\.png" alt="Northlight" width="180"/, html)
    @kit.destroy!
    assert_equal plain, html
  end

  test "an email's own look wins over the kit" do
    @kit.update!(look: {"colors" => {"primary" => "#7c2d12"}})
    @campaign.body_blocks["theme"] = {"colors" => {"primary" => "#14532d"}}

    assert_includes html, "#14532d"
    refute_includes html, "#7c2d12"
  end

  test "the team's name stands in until the kit has one" do
    @team.update!(name: "Harbor Coffee")
    assert_equal "Harbor Coffee", EmailBlocks.brand_for(@team)[:name]
    @kit.update!(name: "  Northlight  ")
    assert_equal "Northlight", EmailBlocks.brand_for(@team.reload)[:name]
    @kit.update!(name: " ")
    assert_equal "Harbor Coffee", EmailBlocks.brand_for(@team.reload)[:name]
  end

  test "a name can't add merge tags or markup to an email" do
    @kit.update!(name: "{{ email }} <b>x</b> {% raw %}", logo_url: "https://a.example/logo.png")

    refute_match(/\{\{ ?email|<b>x|\{% ?raw/, html)
    @campaign.save!
    assert_includes CampaignRenderer.new(campaign: @campaign, subscriber: @campaign.placeholder_preview_subscriber).call.html, "&lt;b&gt;x"
  end

  test "refuses what can't go in an email, with the reason" do
    {
      {look: {"colors" => {"primary" => "red;}"}}} => /colors\.primary must be a hex color/,
      {look: {"fonts" => {"body" => "Comic Sans"}}} => /must be one of Georgia/,
      {look: {"css" => {}}} => /is not a brand setting/,
      {look: {"button" => "x"}} => /must be an object/,
      {look: []} => /must be an object/,
      {logo_url: "http://a.example/x.png"} => /https/,
      {logo_url: "https://a.example/x.png\" onerror=\"y"} => /https/,
      {logo_url: "https://a.example/{{ email }}.png"} => /https/,
      {logo_dark_url: "https://a.example/x.png"} => /needs a main logo/,
      {logo_width: 4000} => /must be in/,
      {logo_tone: "loud"} => /not included/,
      {name: "x" * 101} => /too long/
    }.each do |attributes, message|
      kit = BrandKit.new(team: @team, **attributes)
      refute kit.valid?, attributes.inspect
      assert_match message, kit.errors.full_messages.to_sentence
    end
  end

  test "goes with its team" do
    @kit.save!
    assert_difference("BrandKit.count", -1) { @team.reload.destroy! }
  end
end
