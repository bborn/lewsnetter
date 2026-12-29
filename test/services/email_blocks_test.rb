require "test_helper"

class EmailBlocksTest < ActiveSupport::TestCase
  setup do
    @team = create(:team, name: "Northlight & Sons")
    @team.create_ses_configuration!(physical_postal_address: "118 Quay Street\nDuluth, MN 55802") unless @team.ses_configuration
    @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
    @blocks = JSON.parse(file_fixture("email_blocks/shop.json").read)
    @campaign = @team.campaigns.create!(subject: "Bowls for {{ first_name | default: \"you\" }}", preheader: "Back on the shelf", sender_address: @sender, body_blocks: @blocks)
    @subscriber = subscriber("alice@example.com", "Alice Smith")
  end

  def subscriber(email, name, attributes = {})
    @team.subscribers.create!(email: email, name: name, external_id: email, subscribed: true, custom_attributes: attributes)
  end

  def render(campaign = @campaign, subscriber = @subscriber, **options)
    CampaignRenderer.new(campaign: campaign, subscriber: subscriber, **options).call
  end

  def text_block(text, id: "extra") = {"id" => id, "type" => "text", "props" => {"text" => text}, "style" => {}, "mobile" => {}}

  def with_blocks(*extra) = @blocks.merge("blocks" => extra + @blocks["blocks"])

  # The actions asked of the compiler while the block runs.
  def compiler_calls(instead = nil)
    calls = []
    compiler = EmailBlocks::Compiler.method(:call).unbind
    EmailBlocks::Compiler.define_singleton_method(:call) do |request, **options|
      calls << request[:action]
      instead&.call
      compiler.bind_call(self, request, **options)
    end
    yield
    calls
  ensure
    EmailBlocks::Compiler.define_singleton_method(:call, compiler)
  end

  test "the JavaScript rules pass their own tests" do
    output, status = Open3.capture2e("node", "--test", Rails.root.join("test/javascript/email_blocks.test.mjs").to_s, chdir: Rails.root.to_s)
    assert status.success?, output
  end

  test "a block campaign renders with this person's details, unsubscribe link, address and preheader" do
    result = render
    assert_includes result.html, "Hi Alice, we opened the kiln"
    assert_includes result.html, "118 Quay Street, Duluth, MN 55802"
    assert_includes result.html, "Northlight &amp; Sons"
    assert_equal 1, result.html.scan("118 Quay Street").size
    assert_includes result.html, result.unsubscribe_url
    assert_match(/<div style="display:none[^>]*>Back on the shelf/, result.html)
    assert_equal "Bowls for Alice", result.subject
    assert_includes result.text, "The blue bowls are back"
    refute_match(/\{\{|\{%/, result.html)
    assert_empty CampaignSendCheck.new(@campaign).problems
  end

  test "someone with no name gets the fallback" do
    assert_includes render(@campaign, subscriber("x@example.com", nil)).html, "Hi there, we opened"
  end

  test "values from a subscriber are data, in text and in links" do
    @campaign.update!(body_blocks: with_blocks(
      text_block('<p>From {{ city | default: "your \'town\'" }}: <a href="https://a.example/{{ path }}">go</a> <a href="{{ site }}">site</a></p>')
    ))
    evil = subscriber("e@example.com", "Eve", "city" => "<img src=x onerror=alert(1)>{{ email }}{% if %}", "path" => "\"><script>x</script>", "site" => "javascript:alert(1)")
    html = render(@campaign, evil).html
    refute_match(/<script|<img src=x|href="javascript:/, html)
    assert_includes html, "&lt;img src=x onerror=alert(1)&gt;{{ email }}{% if %}"
    assert_includes html, render(@campaign, evil).unsubscribe_url
  end

  test "an ordinary block email keeps its HTML exactly as compiled" do
    html = render.html
    assert_equal html, CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).send(:neutralize_unsafe_hrefs, html)
  end

  test "deeply nested HTML doesn't stop the links from being checked" do
    renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber)
    html = "<html><body>#{"<div>" * 1000}<a href=\"https://example.com\">go</a></body></html>"
    assert_equal html, renderer.send(:neutralize_unsafe_hrefs, html)
  end

  test "opens and clicks are tracked, and the unsubscribe link is left alone" do
    delivery = Delivery.create!(campaign: @campaign, subscriber: @subscriber, status: "sent")
    result = render(delivery: delivery)
    assert_includes result.html, "/unsubscribe/"
    refute_match(/href="https:\/\/northlightpottery\.example\/shop"/, result.html)
    assert_match(/<img[^>]*width="1"[^>]*height="1"/, result.html)
  end

  test "the email is compiled once however many people get it" do
    @campaign.update_column(:subject, "Unique #{SecureRandom.hex}")
    calls = compiler_calls do
      5.times { |i| render(@campaign, subscriber("p#{i}@example.com", "P#{i}")) }
      render(Campaign.find(@campaign.id))
    end
    assert_equal ["compile"], calls
  end

  test "a real send goes through the job and records each delivery" do
    bob = subscriber("bob@example.com", "Bob")
    @campaign.update!(all_subscribers_confirmed: true)
    SendCampaignJob.perform_now(@campaign.id)
    assert_equal "sent", @campaign.reload.status
    assert_equal [@subscriber.id, bob.id].sort, @campaign.deliveries.pluck(:subscriber_id).sort
  end

  test "an email with no footer block is held back, not sent" do
    @campaign.update!(body_blocks: @blocks.merge("blocks" => @blocks["blocks"].reject { |b| b["type"] == "footer" }))
    assert_equal [CampaignSendCheck::NO_UNSUBSCRIBE_LINK], CampaignSendCheck.new(@campaign).problems
  end

  test "wrong blocks aren't saved, and the message says what to fix" do
    @campaign.body_blocks = with_blocks(text_block("<p>Hi</p>").merge("style" => {"size" => 900}))
    refute @campaign.save
    assert_match(/text extra style\.size: must be between 12 and 40px, got 900/, @campaign.errors.full_messages.join)

    @campaign.body_blocks = with_blocks(text_block("<p>{% if first_name %}Hi</p>"))
    refute @campaign.save
    assert_match(/text extra: .*'if' tag was never closed/, @campaign.errors.full_messages.join)

    [[], "text", {"v" => 1}].each do |value|
      @campaign.body_blocks = value
      refute @campaign.valid?, value.inspect if value.present?
    end
  end

  test "invisible line breaks from pasted text don't break saving or sending" do
    @team.update_column(:name, "North\u2028light")
    @campaign.update!(subject: "Big\u2028news", body_blocks: with_blocks(text_block("<p>One\u2028two\u2029three</p>")))
    assert_includes render(@campaign.reload).html, "One\u2028two"
  end

  test "merge tags that only close inside something the compiler drops are refused" do
    ["<p>{% if first_name %}hi<!-- {% endif %} --></p>", '<p>{% if first_name %}hi<a title="{% endif %}" href="https://x.example">l</a></p>'].each do |text|
      @campaign.body_blocks = with_blocks(text_block(text))
      refute @campaign.valid?, text
      assert_match(/merge tags don't add up/, @campaign.errors.full_messages.join)
    end
  end

  test "a team name or subject that looks like a merge tag can't break the email" do
    @team.update_column(:name, "Acme {% if {{x")
    @campaign.update!(subject: "Hi {% if", body_blocks: with_blocks({"id" => "logo2", "type" => "logo", "props" => {}, "style" => {}}))
    result = render(@campaign.reload)
    assert_includes result.html, "Acme { % if { {x"
    assert_includes result.html, result.unsubscribe_url
  end

  test "merge tags holding < and conditional links work" do
    @campaign.update!(body_blocks: with_blocks(
      text_block('<p>{% if seats < 5 and plan != "<a" %}Few{% else %}Many{% endif %} <em>seats</em></p>'),
      {"id" => "go", "type" => "button", "props" => {"text" => "Go", "href" => "{% if plan %}https://a.example/p{% else %}https://a.example/x{% endif %}"}, "style" => {}}
    ))
    html = render(@campaign, subscriber("s@example.com", "S", "seats" => 2)).html
    assert_includes html, "Few <em>seats</em>"
    assert_includes html, 'href="https://a.example/x"'
  end

  test "when the compiler is down, a send stops before anyone and can start again" do
    @campaign.update!(all_subscribers_confirmed: true)
    @campaign.update_column(:subject, "Unique #{SecureRandom.hex}")
    down = -> { raise EmailBlocks::Worker::Unavailable, "down" }
    compiler_calls(down) do
      assert_equal [CampaignSendCheck::COMPILER_DOWN], CampaignSendCheck.new(@campaign).problems
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@subscriber])
      assert_equal [[@subscriber], CampaignSendCheck::COMPILER_DOWN], [result.refused, result.refusal]
      SendCampaignJob.perform_now(@campaign.id)
    end
    assert_equal "draft", @campaign.reload.status
    assert_empty @campaign.deliveries
    SendCampaignJob.perform_now(@campaign.id)
    assert_equal "sent", @campaign.reload.status
  end

  test "a subject has a limit, and an old longer one is cut for the compiler" do
    refute @campaign.tap { |c| c.subject = "x" * 10_001 }.valid?
    @campaign.reload.update_column(:subject, "x" * 50_000)
    assert @campaign.reload.valid?
    assert_operator EmailBlocks.compile(@campaign).html[/<title>(.*?)<\/title>/m, 1].strip.size, :<=, 10_000
  end

  test "changing the Markdown of a block campaign is refused, not ignored" do
    assert_raises(ActiveRecord::RecordInvalid) { @campaign.update!(body_markdown: "New copy") }
  end

  test "a condition inside one block works" do
    @campaign.update!(body_blocks: with_blocks(text_block('<p>{% if plan == "pro" %}Thanks for going pro{% else %}Hello{% endif %}</p>')))
    assert_includes render(@campaign, subscriber("pro@example.com", "Pro", "plan" => "pro")).html, "Thanks for going pro"
    refute_includes render.html, "Thanks for going pro"
  end

  test "blocks don't mix with a template or plain text, and freeze once sent" do
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body></mj-body></mjml>")
    refute @campaign.tap { |c| c.email_template = template }.valid?
    refute @campaign.reload.tap { |c| c.assign_attributes(plain_text_only: true, body_markdown: "x") }.valid?
    @campaign.reload.update_column(:status, "sent")
    @campaign.body_blocks = with_blocks(text_block("<p>Late</p>"))
    refute @campaign.valid?
  end

  test "campaigns without blocks don't touch the block compiler" do
    template = @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    campaign = @team.campaigns.create!(subject: "Old", email_template: template, sender_address: @sender, body_markdown: "Hello {{first_name}}")
    assert_equal ["mjml"], compiler_calls { assert_includes render(campaign).html, "Hello Alice" }
  end
end
