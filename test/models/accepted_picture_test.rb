require "test_helper"
require "support/block_email_tools"

class AcceptedPictureTest < ActiveSupport::TestCase
  include BlockEmailTools

  OUTSIDE = "https://cdn.example/bowls.jpg"
  TAGGED = "https://cdn.example/{{ email }}.jpg"

  def picture_email(*addresses, team: @team, **attributes)
    blocks = addresses.each_with_index.map { |src, i| {"id" => "pic#{i}", "type" => "image", "props" => {"src" => src, "alt" => "Bowls"}, "style" => {}, "mobile" => {}} }
    team.campaigns.create!(subject: "Bowls", body_blocks: {"v" => 1, "theme" => {}, "blocks" => blocks}, **attributes)
  end

  def waiting(campaign) = EmailBlocks.waiting_pictures(campaign.reload)

  def upload(team = @team)
    image = team.email_images.new(content_type: "image/png", original_filename: "logo.png")
    image.file.attach(io: Rails.root.join("public/icon.png").open, filename: "logo.png", content_type: "image/png")
    image.tap(&:save!)
  end

  test "a yes counts for the exact address, for the whole team, and for nobody else" do
    others = ["#{OUTSIDE}?a=1", "https://cdn.example/Bowls.jpg", "https://cdn.example/other.jpg"]
    campaign = picture_email(OUTSIDE, *others)
    assert_equal [OUTSIDE, *others], waiting(campaign)

    AcceptedPicture.accept(campaign, OUTSIDE, user: @user)
    assert_equal others, waiting(campaign)
    assert_empty waiting(picture_email(OUTSIDE))
    assert_equal [OUTSIDE], waiting(picture_email(OUTSIDE, team: @stranger))
  end

  test "an address with a merge tag counts only in the email it was accepted in" do
    campaign = picture_email(TAGGED, "{{ photo }}")
    [TAGGED, "{{ photo }}"].each { |address| AcceptedPicture.accept(campaign, address, user: @user) }
    assert_empty waiting(campaign)
    assert_equal [TAGGED, "{{ photo }}"], waiting(picture_email(TAGGED, "{{ photo }}"))
  end

  test "a yes to an address that goes on after a line break isn't kept" do
    ["#{OUTSIDE}\nhttps://elsewhere.example/a.jpg", "#{OUTSIDE}\n", "{{ photo }}\r\nmore", "http://cdn.example/a.jpg"].each do |address|
      refute AcceptedPicture.accept(picture_email, address, user: @user).persisted?, address.inspect
    end
    assert_equal 0, AcceptedPicture.count
  end

  test "the team's uploads and its logo never wait, unless anything in the address was changed" do
    image = upload
    BrandKit.create!(team: @team, logo_url: "https://cdn.example/logo.png")
    @team.reload
    assert_empty waiting(picture_email(image.public_url, "https://cdn.example/logo.png"))

    changed = [image.public_url + "?x=1", image.public_url + "#x", image.public_url.sub("https://", "https://x."), upload(@stranger).public_url]
    assert_equal changed, waiting(picture_email(*changed))
  end

  test "a waiting picture's address isn't in the email, and stops the send until someone says yes" do
    campaign = picture_email(OUTSIDE, TAGGED)
    html = CampaignRenderer.new(campaign: campaign, subscriber: Subscriber.new(team: @team, email: "ada@example.com", custom_attributes: {})).call.html
    refute_includes html, "cdn.example"
    problems = CampaignSendCheck.new(campaign).problems.grep(/waiting for a person/)
    assert_equal 2, problems.size
    assert_includes problems.last, TAGGED

    [OUTSIDE, TAGGED].each { |address| AcceptedPicture.accept(campaign, address, user: @user) }
    assert_empty CampaignSendCheck.new(campaign.reload).problems.grep(/waiting for a person/)
    assert_includes EmailBlocks.compile(campaign).html, OUTSIDE
  end

  test "no agent tool can say yes, whatever way the picture gets into an email" do
    first = call(Mcp::Tools::Emails::Create, subject: "Hi", blocks: [{type: "image", props: {src: OUTSIDE, alt: "Bowls"}}])[:email]
    campaign = @team.campaigns.find_by!(id: first[:id])
    assert_equal [OUTSIDE], waiting(campaign)

    block = campaign.body_blocks["blocks"].find { |b| b["type"] == "image" }
    result = call(Mcp::Tools::Emails::Edit, id: campaign.id, revision: revision(campaign), ops: [{op: "insert", block: block.slice("type", "props")}, {op: "update", id: block["id"], props: {src: TAGGED}}])
    assert result[:saved]
    assert(result[:before_sending].any? { |line| line.include?("waiting for a person") && line.include?(TAGGED) })

    copy = call(Mcp::Tools::Emails::Create, subject: "Copy", copy_from: campaign.id)[:email]
    assert_equal [TAGGED, OUTSIDE].sort, waiting(@team.campaigns.find_by!(id: copy[:id])).sort
    refute_includes call(Mcp::Tools::Emails::Preview, id: campaign.id, html: true)[:html], "cdn.example"
    assert_empty AcceptedPicture.all
  end

  test "an agent can only set a logo the team already has or uses" do
    assert_includes refusal(Mcp::Tools::Brand::Update, logo_url: OUTSIDE), "A person has to add this logo on the Brand page: #{OUTSIDE}"
    BrandKit.create!(team: @team, logo_url: "https://cdn.example/logo.png")
    @team.reload
    assert_match(/Brand page/, refusal(Mcp::Tools::Brand::Update, logo_dark_url: OUTSIDE))
    call(Mcp::Tools::Brand::Update, name: "Northlight")
    call(Mcp::Tools::Brand::Update, logo_dark_url: upload.public_url)
    AcceptedPicture.accept(picture_email, OUTSIDE, user: @user)
    call(Mcp::Tools::Brand::Update, logo_url: OUTSIDE)
    assert_equal OUTSIDE, BrandKit.find_by!(team: @team).logo_url
  end
end
