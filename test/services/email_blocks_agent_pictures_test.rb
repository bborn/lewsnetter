# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

# Merge tags in the addresses of pictures: a person can use them, an agent can't
# add them or change what they stand for.
class EmailBlocksAgentPicturesTest < ActiveSupport::TestCase
  include BlockEmailTools

  PLAIN = "https://cdn.example/bowls.jpg"
  PHOTO = "https://cdn.example/{{ photo }}.jpg"
  TAGGED = [
    "{{ photo }}", PHOTO, "https://{{ email }}.example/a.jpg", "https://cdn.example/{% if a %}b{% endif %}.jpg",
    "https://cdn.example/%7B%7Bemail%7D%7D.jpg", "https://cdn.example/%7b%7Bemail%7D%7D.jpg",
    "https://cdn.example/&#123;&#123;email}}.jpg", "https://cdn.example/&lbrace;{email}}.jpg", "https://cdn.example/&amp;#x7b;{email}}.jpg",
    "https://cdn.example/%257B%257Bemail%257D%257D.jpg"
  ].freeze

  def block(type, id, **props) = {"id" => id, "type" => type, "props" => props.deep_stringify_keys, "style" => {}, "mobile" => {}}

  # What a person made in the editor.
  def email(*blocks) = @team.campaigns.create!(subject: "Bowls", body_blocks: {"v" => 1, "theme" => {}, "blocks" => [*blocks, block("text", "words", text: "<p>Hi</p>")]})

  def picture(src, id = "pic") = block("image", id, src: src, alt: "Bowls")

  def edit(campaign, *ops) = call(Mcp::Tools::Emails::Edit, id: campaign.id, revision: revision(campaign), ops: ops)

  def refused(campaign, *ops)
    before = revision(campaign)
    refusal(Mcp::Tools::Emails::Edit, id: campaign.id, revision: before, ops: ops).tap { assert_equal before, revision(campaign) }
  end

  def words(text) = {op: "update", id: "words", props: {text: "<p>#{text}</p>"}}

  test "an agent can't write a merge tag into a picture's address, however it is written" do
    campaign = email(picture(PLAIN))
    TAGGED.each do |src|
      image = {type: "image", props: {src: src, alt: "Bowls"}}
      assert_includes refused(campaign, {op: "update", id: "pic", props: {src: src}}), "can't have a merge tag", src
      assert_includes refused(campaign, {op: "insert", block: {type: "columns", columns: [[image], [{type: "text", props: {text: "<p>x</p>"}}]]}}), "can't have a merge tag", src
      assert_no_difference(-> { Campaign.count }) do
        assert_includes refusal(Mcp::Tools::Emails::Create, subject: "Hi", blocks: [image]), "can't have a merge tag", src
      end
    end
    assert edit(campaign, {op: "update", id: "pic", props: {src: "https://elsewhere.example/a%20b.jpg?w=1&h=2"}})[:saved]
  end

  test "an address nobody could read is refused with a message too" do
    src = "https://cdn.example/{{ ph &amp;amp;#125;&#38;#125;' }}.jpg"
    assert_includes refusal(Mcp::Tools::Emails::Create, subject: "Hi", blocks: [{type: "image", props: {src: src, alt: "Bowls"}}]), "can't have a merge tag"
  end

  test "what a person put in can stay, be copied and be taken out" do
    campaign = email(picture(PHOTO))
    assert edit(campaign, words("Hello"), {op: "insert", block: {type: "image", props: {src: PHOTO, alt: "Again"}}})[:saved]
    copy = call(Mcp::Tools::Emails::Create, subject: "Copy", copy_from: campaign.id)[:email][:id]
    assert_includes @team.campaigns.find_by!(id: copy).body_blocks.to_s, PHOTO
    assert edit(campaign, {op: "remove", id: "pic"})[:saved]
  end

  test "an agent can't give a name in a picture's address another value" do
    campaign = email(picture(PHOTO))
    [
      "{% assign photo = email %}Hi", "{%- capture photo -%}{{ email }}{%- endcapture -%}", "{% for photo in tags %}x{% endfor %}",
      "{% if email %}{% assign photo = email %}{% endif %}", "{% assign &#112;hoto = email %}", "{<script></script>% assign photo = email %}"
    ].each { |text| assert_includes refused(campaign, words(text)), "uses “photo”", text }
    assert_includes refused(campaign, {op: "update", id: "pic", props: {alt: "{% assign photo = email %}"}}), "uses “photo”"
    assert_includes refused(campaign, {op: "insert", block: {type: "button", props: {text: "{% assign photo = email %}Go", href: "https://example.com"}}}), "uses “photo”"

    assert edit(campaign, words("{% assign city = email %}{{ city }}"))[:saved]
    looked_up = email(picture("https://cdn.example/{{ [which] }}.jpg"))
    assert_includes refused(looked_up, words("{% assign city = email %}")), "uses “city”"
  end

  test "the names are the ones the email really has: each tag is decoded once" do
    values = {"photo" => "found", "first_name" => "found"}
    {"ph&#111;to" => "photo", "&#112;hoto" => "photo", "first&#95;name" => "first_name", "ph&#x6f;to" => "ph", "ph&amp;#111;to" => "ph"}.each do |written, name|
      campaign = email(picture("https://cdn.example/{{ #{written} }}.jpg"))
      assert_includes refused(campaign, words("{% capture #{name} %}{{ email }}{% endcapture %}")), "uses “#{name}”", written
      html = CampaignRenderer.new(campaign: campaign, subscriber: Subscriber.new(team: @team, email: "ada@example.com", custom_attributes: values)).call.html
      assert_equal values.key?(name), html.include?("cdn.example/found.jpg"), written
    end
    campaign = email(picture("https://cdn.example/{{ ph }}.jpg"))
    assert_includes refused(campaign, words("{% capture ph&amp;#111;to %}{{ email }}{% endcapture %}")), "uses “ph”"
  end

  test "values a person set themselves can stay, but not be changed, built on, moved or taken out" do
    campaign = email(block("text", "own", text: "<p>{% assign photo = city %}Hi</p>"), picture(PHOTO))
    assert edit(campaign, words("Hello"))[:saved]
    assert_includes refused(campaign, {op: "update", id: "own", props: {text: "<p>{% assign photo = email %}Hi</p>"}}), "uses “photo”"
    assert_includes refused(campaign, words("{% assign city = email %}")), "uses “photo”"
    assert_includes refused(campaign, {op: "remove", id: "own"}), "which details go into the address"
    assert_includes refused(campaign, {op: "move", id: "own", index: 2}), "which details go into the address"
    assert edit(campaign, {op: "remove", id: "own"}, {op: "remove", id: "pic"})[:saved]

    text = "<p>{% capture photo %}{% if city %}{{ city }}{% else %}x{% endif %}{% endcapture %}{% for photo in tags %}{{ photo }}{% endfor %}Hi</p>"
    campaign = email(picture(PHOTO), block("text", "own", text: text))
    assert edit(campaign, words("Hello"))[:saved]
    assert_includes refused(campaign, {op: "update", id: "own", props: {text: text.sub("{{ city }}", "{{ email }}")}}), "uses “photo”"
  end

  test "a brand logo can't have an encoded tag from an agent, and one that is there can stay" do
    encoded = "https://cdn.example/%7B%7Bemail%7D%7D.png"
    assert_includes refusal(Mcp::Tools::Brand::Update, logo_url: encoded), "can't have a merge tag"
    assert_includes refusal(Mcp::Tools::Brand::Update, logo_url: PLAIN, logo_dark_url: encoded), "can't have a merge tag"
    assert_nil BrandKit.find_by(team: @team)
    @team.create_brand_kit!(logo_url: encoded)
    assert call(Mcp::Tools::Brand::Update, name: "Northlight")[:brand]
    @team.reload
    assert_includes refused(email, words("{% assign email = name %}")), "uses “email”"
  end
end
