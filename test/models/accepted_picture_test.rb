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

  def each_image(doc, &block)
    doc["blocks"].flat_map { |b| [b, *b["columns"]&.flatten(1)] }.each { |b| block.call(b["props"]) if b["type"] == "image" }
  end

  def picture_queries(&block)
    count = 0
    watch = ->(*, payload) { count += 1 if payload[:sql].match?(/accepted_pictures|email_images|active_storage/) && !payload[:cached] }
    ActiveSupport::Notifications.subscribed(watch, "sql.active_record", &block)
    count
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

  test "an encoded tag is a tag: its yes stays in one email, and it can't be a logo" do
    encoded = "https://cdn.example/%7B%7Bemail%7D%7D.jpg"
    campaign = picture_email(encoded)
    AcceptedPicture.accept(campaign, encoded, user: @user)
    assert_empty waiting(campaign)
    assert_equal [encoded], waiting(picture_email(encoded))
    assert_equal ["logo_url"], BrandKit.new(team: @team, logo_url: encoded).tap(&:valid?).errors.attribute_names.map(&:to_s)
    assert BrandKit.new(team: @team, logo_url: "https://cdn.example/%7Bb%7D.png").valid?
  end

  test "a yes doesn't count while the email gives a name in the address another value" do
    photo = "https://cdn.example/{{ photo }}.jpg"
    campaign = picture_email(photo, TAGGED, OUTSIDE)
    [photo, TAGGED, OUTSIDE].each { |address| AcceptedPicture.accept(campaign, address, user: @user) }
    assert_empty waiting(campaign)
    fine = campaign.body_blocks

    {
      "alt text" => ["image", {"src" => OUTSIDE, "alt" => "{% assign photo = email %}"}],
      "label" => ["button", {"text" => "Go{%- capture photo -%}{{ email }}{%- endcapture -%}", "href" => "https://example.com"}],
      "text" => ["text", {"text" => "<p>{% for photo in tags %}x{% endfor %}</p>"}],
      "inside another tag" => ["text", {"text" => "<p>{% if email %}{% assign photo = email %}{% endif %}</p>"}],
      "written with entities" => ["text", {"text" => "<p>{% assign &#112;hoto = email %}</p>"}],
      "split by markup" => ["text", {"text" => "<p>{<script></script>% assign photo = email %}</p>"}]
    }.each do |where, (type, props)|
      extra = {"id" => "extra", "type" => type, "props" => props, "style" => {}, "mobile" => {}}
      campaign.body_blocks = fine.merge("blocks" => [extra, *fine["blocks"]])
      assert_equal({photo => "photo"}, EmailBlocks.held_pictures(campaign), where)
      assert_equal [photo], EmailBlocks.waiting_pictures(campaign), where
      html = CampaignRenderer.new(campaign: campaign, subscriber: Subscriber.new(team: @team, email: "ada@example.com", custom_attributes: {})).call.html
      assert_equal 1, html.scan("cdn.example/ada").size, where
      assert(EmailBlocks.compile(campaign).checks.any? { |check| check["level"] == "stop" && check["detail"].include?("“photo”") }, where)
    end

    # Another name is no reason to wait, and neither is one that was taken out.
    other = {"id" => "extra", "type" => "text", "props" => {"text" => "<p>{% assign city = email %}{{ city }}</p>"}, "style" => {}, "mobile" => {}}
    campaign.body_blocks = fine.merge("blocks" => [other, *fine["blocks"]])
    assert_empty EmailBlocks.waiting_pictures(campaign)
    campaign.body_blocks = fine
    assert_empty EmailBlocks.waiting_pictures(campaign)
  end

  test "a letter written as its code in the address doesn't hide its name" do
    ["ph&#111;to", "&#112;hoto", "ph&#x6f;to", "ph&amp;#111;to"].each do |name|
      src = "https://cdn.example/{{ #{name} }}.jpg"
      id = call(Mcp::Tools::Emails::Create, subject: "Hi", blocks: [{id: "words", type: "text", props: {text: "<p>Hi</p>"}}, {type: "image", props: {src: src, alt: "Bowls"}}])[:email][:id]
      campaign = @team.campaigns.find_by!(id: id)
      AcceptedPicture.accept(campaign, src, user: @user)
      assert_empty waiting(campaign)

      result = call(Mcp::Tools::Emails::Edit, id: id, revision: revision(campaign), ops: [{op: "update", id: "words", props: {text: "<p>{% assign photo = email %}Hi</p>"}}])
      html = CampaignRenderer.new(campaign: campaign.reload, subscriber: Subscriber.new(team: @team, email: "ada@example.com", custom_attributes: {})).call.html
      refute_includes html, "/ada", name
      next if name.include?("&amp;") && waiting(campaign).empty?
      assert_equal [src], waiting(campaign), name
      assert(result[:before_sending].any? { |line| line.include?("“photo”") }, name)
    end

    underscore = "https://cdn.example/{{ first&#95;name }}.jpg"
    campaign = picture_email(underscore)
    AcceptedPicture.accept(campaign, underscore, user: @user)
    campaign.body_blocks["blocks"] << {"id" => "extra", "type" => "text", "props" => {"text" => "<p>{% capture first_name %}{{ email }}{% endcapture %}</p>"}, "style" => {}, "mobile" => {}}
    assert_equal({underscore => "first_name"}, EmailBlocks.held_pictures(campaign))
  end

  test "a picture nobody said yes to yet can't be agreed to either while its name is set" do
    photo = "https://cdn.example/{{ photo }}.jpg"
    campaign = picture_email(photo)
    campaign.body_blocks["blocks"] << {"id" => "extra", "type" => "text", "props" => {"text" => "<p>{% assign photo = email %}Hi</p>"}, "style" => {}, "mobile" => {}}
    assert_equal({photo => "photo"}, EmailBlocks.held_pictures(campaign))
  end

  test "a name set in the address itself, or looked up by another, never counts as agreed" do
    own = "https://cdn.example/{% assign photo = email %}{{ photo }}.jpg"
    looked_up = "https://cdn.example/{{ [which] }}.jpg"
    campaign = picture_email(own, looked_up)
    [own, looked_up].each { |address| AcceptedPicture.accept(campaign, address, user: @user) }
    assert_equal [own, looked_up], waiting(campaign)
  end

  test "an agent can use a tag only after a fixed site, and copy what a person put in" do
    ["{{ photo }}", "https://{{ email }}.example/a.jpg", "https://cdn.example{{ email }}/a.jpg", "https://%7B%7Bemail%7D%7D/a.jpg",
      "https://&Tab;/{{ photo }}", "https://&NewLine;/{{ photo }}", "https://a&sol;/{{ photo }}", "https://cdn.example&commat;evil.example/{{ photo }}", "https://cdn.example@evil.example/{{ photo }}"].each do |src|
      blocks = [{type: "image", props: {src: src, alt: "Bowls"}}]
      assert_includes refusal(Mcp::Tools::Emails::Create, subject: "Hi", blocks: blocks), "only after a fixed site"
      campaign = picture_email(OUTSIDE)
      assert_includes refusal(Mcp::Tools::Emails::Edit, id: campaign.id, revision: revision(campaign), ops: [{op: "update", id: "pic0", props: {src: src}}]), "only after a fixed site"
    end

    campaign = picture_email("{{ photo }}")
    AcceptedPicture.accept(campaign, "{{ photo }}", user: @user)
    assert call(Mcp::Tools::Emails::Edit, id: campaign.id, revision: revision(campaign), ops: [{op: "insert", block: {type: "image", props: {src: "{{ photo }}", alt: "Again"}}}])[:saved]
    assert_empty waiting(campaign)
  end

  test "the team's uploads and its logo never wait, unless anything in the address was changed" do
    image = upload
    BrandKit.create!(team: @team, logo_url: "https://cdn.example/logo.png")
    @team.reload
    assert_empty waiting(picture_email(image.public_url, "https://cdn.example/logo.png"))

    changed = [image.public_url + "?x=1", image.public_url + "#x", image.public_url.sub("https://", "https://x."), upload(@stranger).public_url]
    assert_equal changed, waiting(picture_email(*changed))
  end

  test "an upload keeps counting when the team's link host changes, on hosts the team has had and no others" do
    config = @team.create_ses_configuration!(physical_postal_address: "118 Quay Street, Duluth, MN 55802")
    image = upload
    addresses = ["", "mail.first.example", "mail.second.example"].map { |host| config.update!(unsubscribe_host: host) && EmailImage.find(image.id).public_url }
    assert_equal 3, addresses.uniq.size
    assert_empty waiting(picture_email(*addresses))
    elsewhere = image.public_url.sub(%r{//[^/]+}, "//ada-example-com.elsewhere.example")
    assert_equal [elsewhere], waiting(picture_email(elsewhere))
  end

  test "a scheduled email with uploads goes out after the link host changes, and looks them up once" do
    config = @team.create_ses_configuration!(physical_postal_address: "118 Quay Street, Duluth, MN 55802", unsubscribe_host: "mail.first.example")
    doc = JSON.parse(file_fixture("email_blocks/shop.json").read)
    each_image(doc) { |props| props["src"] = upload.public_url }
    sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
    campaign = @team.campaigns.create!(subject: "Bowls", body_blocks: doc, sender_address: sender, status: "scheduled", scheduled_for: 1.minute.ago, all_subscribers_confirmed: true)
    assert_operator EmailBlocks.pictures(doc).size, :>, 2
    people = Array.new(5) { |i| @team.subscribers.create!(email: "p#{i}@example.com", external_id: "p#{i}", subscribed: true) }
    config.update!(unsubscribe_host: "mail.second.example")

    asked = ->(count) { picture_queries { SesSender.send_bulk(campaign: Campaign.find(campaign.id), subscribers: people.first(count)) } }
    counts = [1, 5].map { |count| asked.call(count) }
    assert_equal [2, 2], counts

    @team.subscribers.create!(email: "last@example.com", external_id: "last", subscribed: true)
    SendCampaignJob.perform_now(campaign.id, from_scheduler: true)
    assert_equal ["sent", 6], [campaign.reload.status, campaign.deliveries.where(status: "sent").count]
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
