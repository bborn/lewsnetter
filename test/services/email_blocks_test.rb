require "test_helper"
require "support/accepted_pictures"

class EmailBlocksTest < ActiveSupport::TestCase
  include AcceptedPictures

  setup do
    @team = create(:team, name: "Northlight & Sons")
    @team.create_ses_configuration!(physical_postal_address: "118 Quay Street\nDuluth, MN 55802") unless @team.ses_configuration
    @sender = @team.sender_addresses.create!(email: "from@example.com", name: "Sender", verified: true, ses_status: "verified")
    @blocks = JSON.parse(file_fixture("email_blocks/shop.json").read)
    @campaign = @team.campaigns.create!(subject: "Bowls for {{ first_name | default: \"you\" }}", preheader: "Back on the shelf", sender_address: @sender, body_blocks: @blocks)
    accept_pictures(@campaign)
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
    output, status = Open3.capture2e("node", "--test", *Rails.root.glob("test/javascript/*.test.mjs").map(&:to_s), chdir: Rails.root.to_s)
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

  test "links are read by a browser's rules, and an email with safe ones is sent as compiled" do
    renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber)
    filled = renderer.send(:substitute, EmailBlocks.compile(@campaign).html)
    assert_equal filled, renderer.send(:neutralize_unsafe_hrefs, filled)

    changed = renderer.send(:neutralize_unsafe_hrefs, "<p>Hi</p><a href=note:one>1</a><a href='https://a.example/?b=1&amp;c=2'>2</a>")
    assert_equal ["#", "https://a.example/?b=1&c=2"], Nokogiri::HTML5(changed).css("a").map { |a| a["href"] }
  end

  test "only web addresses are tracked" do
    delivery = Delivery.create!(campaign: @campaign, subscriber: @subscriber, status: "sent")
    renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery)
    links = ["https://a.example", "HTTP://a.example", "mailto:a@b.example", "tel:+15550100", "#top", "note:one", ""]
    assert_equal links.first(2), links.select { |link| renderer.send(:trackable_link?, link) }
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
    assert_equal [CampaignSendCheck::NO_FOOTER], CampaignSendCheck.new(@campaign).problems
  end

  test "the footer's link and address have to be in the finished email" do
    result = render
    assert_empty CampaignSendCheck.content_problems(@campaign, result)
    link = Nokogiri::HTML5(result.html).at_css("a.footer-link")
    {
      "no link" => result.html.sub("footer-link", ""),
      "another link" => result.html.sub(%(href="#{link["href"]}"), %(href="https://example.com/")),
      "no address" => result.html.sub("118 Quay Street", "Somewhere"),
      "in a comment" => result.html.sub(/<a [^>]*footer-link/) { "<!-- #{$&}" }
    }.each do |label, html|
      refute_equal result.html, html, label
      changed = result.dup.tap { |copy| copy.html = html }
      assert_equal [CampaignSendCheck::FOOTER_LOST], CampaignSendCheck.content_problems(@campaign, changed), label
    end
  end

  test "a block email with no saved address is held back" do
    @team.ses_configuration.update_columns(physical_postal_address: nil)
    assert_equal [CampaignSendCheck::NO_POSTAL_ADDRESS], CampaignSendCheck.new(@campaign.reload).problems
  end

  test "an email that grows too long once its tags are filled in is held back" do
    @campaign.update!(body_blocks: with_blocks(text_block("<p>{% for i in (1..4000) %}Another line about the bowls. {% endfor %}</p>")))
    assert_equal [CampaignSendCheck::TOO_LONG], CampaignSendCheck.new(@campaign).problems

    @campaign.update!(body_blocks: with_blocks(*Array.new(8) { |i| text_block("<p>#{"word " * 3_000}</p>", id: "long#{i}") }))
    problems = CampaignSendCheck.new(@campaign).problems
    assert_equal 1, problems.size
    assert_match(/\AGmail will cut this email short\. It is \d+ KB/, problems.first)
  end

  test "one person's long details stop their email, not everyone's" do
    @campaign.update!(body_blocks: with_blocks(text_block("<p>{{ story }}</p>")))
    long = subscriber("long@example.com", "Lou", "story" => "word " * 25_000)
    result = SesSender.send_bulk(campaign: @campaign, subscribers: [@subscriber, long, subscriber("bob@example.com", "Bob")])
    assert_equal [2, [long], []], [result.message_ids.size, result.failed.pluck(:subscriber), result.refused]
    assert_includes result.failed.first[:error], CampaignRenderer::TOO_LONG

    # Also when that person is the one the check looks at first.
    @subscriber.update!(custom_attributes: {"story" => "word " * 25_000})
    assert_empty CampaignSendCheck.new(@campaign.reload).problems
    assert_includes render(@campaign, @subscriber).html, "word word", "the author can still look at it"
  end

  # Someone with no details gets a fine email, so that alone says nothing.
  test "an email that fails for everyone on the list is held back" do
    story = {"story" => "word " * 25_000}
    @subscriber.update!(custom_attributes: story)
    others = %w[bob cat dan].map { |name| subscriber("#{name}@example.com", name, story) }
    markdown = @team.campaigns.create!(subject: "Hi", sender_address: @sender, email_template: @team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text>x#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"),
      body_markdown: "{% for i in (1..big) %}{% for j in (1..big) %}{{ i }}{% endfor %}{% endfor %}")
    @campaign.update!(body_blocks: with_blocks(text_block("<p>{{ story }}</p>")))
    [@subscriber, *others].each { |person| person.update!(custom_attributes: story.merge("big" => 100_000)) }

    assert_equal [CampaignSendCheck::TOO_LONG], CampaignSendCheck.new(@campaign.reload).problems
    assert_equal [CampaignSendCheck::TOO_MUCH_WORK], CampaignSendCheck.new(markdown).content_problems

    # One of the first few can get it.
    others.last.update!(custom_attributes: {})
    assert_empty CampaignSendCheck.new(@campaign.reload).problems
    assert_empty CampaignSendCheck.new(markdown.reload).content_problems

    # Slow ones: when there is no time to try them all, it isn't held back.
    others.last.update!(custom_attributes: story)
    stub_const(CampaignSendCheck, :MORE_SECONDS, -1) { assert_empty CampaignSendCheck.new(@campaign.reload).problems }
    assert_equal [CampaignSendCheck::TOO_LONG], CampaignSendCheck.new(@campaign.reload).problems

    # Someone already has it, so the rest of the list can go on.
    Delivery.create!(campaign: @campaign, subscriber: subscriber("eve@example.com", "Eve"), status: "sent")
    assert_empty CampaignSendCheck.new(@campaign.reload).problems
  end

  test "a person's own fields can be written with subscriber in front" do
    @subscriber.update!(custom_attributes: {"town" => "Duluth"})
    @campaign.update!(subject: "For {{ subscriber.first_name }}", body_blocks: with_blocks(text_block("<p>{{subscriber.name}}, {{ subscriber.email }}, {{ subscriber.pet | default: \"no pet\" }}</p>")))
    result = render
    assert_includes result.html, "Alice Smith, alice@example.com, no pet"
    assert_equal "For Alice", result.subject
    assert_empty CampaignSendCheck.new(@campaign).problems
  end

  test "the room that the preheader and tracked links take counts toward the limit" do
    ["", "Back on the shelf", "Bowls & plates " * 40, "Bowls\u00a0" * 100].each do |preheader|
      @campaign.preheader = preheader
      renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, for_send: true,
        delivery: Delivery.find_or_create_by!(campaign: @campaign, subscriber: @subscriber, status: "sent"))
      [20, 90, 900].each do |length|
        links = Array.new(40) { |i| %(<a href="https://a.example/#{i}#{"x" * length}">x</a>) }.join
        html = "<!doctype html><html><head></head><body>#{links}#{"a\u00a0" * 5_000}</body></html>"
        sent = renderer.send(:inject_tracking, renderer.send(:add_preheader, html, preheader)).bytesize
        assert_includes sent..(sent * 1.1), renderer.send(:sent_size, html), "links of #{length}, preheader of #{preheader.length}"
      end
    end
  end

  test "the address is read on its own line" do
    @team.ses_configuration.update!(physical_postal_address: "York House, Leeds, England")
    blocks = @blocks["blocks"].map { |b| (b["type"] == "footer") ? b.merge("props" => {"reason" => "New"}) : b }
    @campaign.reload.update!(body_blocks: @blocks.merge("blocks" => blocks))
    assert_empty CampaignSendCheck.new(@campaign).problems
  end

  test "an unfinished email is held back from subscribers, but can be sent as a test" do
    {
      {"id" => "pic", "type" => "image", "props" => {"src" => ""}, "style" => {}} => "Image block is empty (block pic). Pick an image or delete the block.",
      {"id" => "go", "type" => "button", "props" => {"text" => "Go", "href" => ""}, "style" => {}} => "“Go” goes nowhere (block go). Add a link to the button.",
      text_block("<p><a>here</a></p>") => "A link in the text goes nowhere (block extra). Add an address to it."
    }.each do |block, problem|
      @campaign.update!(body_blocks: with_blocks(block))
      assert_equal [problem], CampaignSendCheck.new(@campaign).problems

      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@subscriber])
      assert_equal [[@subscriber], problem, []], [result.refused, result.refusal, result.message_ids]
      assert_empty @campaign.deliveries.reload

      author = @team.subscribers.new(email: "author@example.com", name: "Author", external_id: "author")
      assert_equal 1, SesSender.send_bulk(campaign: @campaign, subscribers: [author]).message_ids.size
    end
  end

  test "wrong blocks aren't saved, and the message says what to fix" do
    @campaign.body_blocks = with_blocks(text_block("<p>Hi</p>").merge("style" => {"size" => 900}))
    refute @campaign.save
    assert_match(/text extra style\.size: must be between 12 and 40px, got 900/, @campaign.errors.full_messages.join)

    @campaign.body_blocks = with_blocks(text_block("<p>{% if first_name %}Hi</p>"))
    refute @campaign.save
    assert_match(/text extra: {% if %} is never closed. Add {% endif %}/, @campaign.errors.full_messages.join)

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
      assert_match(/{% if %} is never closed/, @campaign.errors.full_messages.join)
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

  test "the footer can't be hidden on phones" do
    footer = @blocks["blocks"].find { |b| b["type"] == "footer" }
    @campaign.body_blocks = @blocks.merge("blocks" => @blocks["blocks"] - [footer] + [footer.merge("mobile" => {"hidden" => true})])
    refute @campaign.valid?
    assert_match(/can't hide the footer on phones/, @campaign.errors.full_messages.join)

    columns = {"id" => "cols", "type" => "columns", "props" => {}, "style" => {}, "mobile" => {"hidden" => true}, "columns" => [[footer], [text_block("<p>x</p>")]]}
    @campaign.body_blocks = @blocks.merge("blocks" => @blocks["blocks"] - [footer] + [columns])
    refute @campaign.valid?
    assert_match(/can't hide the footer on phones/, @campaign.errors.full_messages.join)
  end

  test "what people normally write is accepted" do
    {
      {"id" => "pic", "type" => "image", "props" => {"src" => "https://img.example/{{ first_name }}.png", "alt" => "x"}, "style" => {}} => 'src="https://img.example/Alice.png"',
      {"id" => "pic", "type" => "image", "props" => {"src" => "{{ photo | default: \"https://img.example/none.png\" }}", "alt" => "x"}, "style" => {}} => 'src="https://img.example/none.png"',
      {"id" => "go", "type" => "button", "props" => {"text" => "{{ first_name | default: \"Friend\" }}, see your new spring picks", "href" => "https://a.example"}, "style" => {}} => "Alice, see your new spring picks",
      text_block('<p>Write href="" to { { start }} over</p>') => 'Write href="" to { { start }} over'
    }.each do |block, expected|
      @campaign.update!(body_blocks: with_blocks(block))
      accept_pictures(@campaign)
      assert_includes render.html, expected
      assert_empty CampaignSendCheck.new(@campaign).problems, expected
    end
  end

  test "a merge tag that isn't finished is explained in plain words" do
    {"<p>Hi {{ there</p>" => /{{ starts a merge tag that never ends. Close it with }}/, "<p>5 {% off</p>" => /{% starts a merge tag that never ends. Close it with %}/,
     "<p>{% endif %}</p>" => /doesn't match a {% if %}/, "<p>{% nope %}</p>" => /{% nope %} isn't a merge tag we know/}.each do |text, message|
      @campaign.body_blocks = with_blocks(text_block(text))
      refute @campaign.valid?, text
      assert_match message, @campaign.errors.full_messages.join
      refute_match(/Liquid/, @campaign.errors.full_messages.join)
    end
  end

  test "a footer nobody can read stops the send, in light or dark" do
    [{"colors" => {"muted" => "#ffffff", "ink" => "#ffffff"}}, {"dark" => {"muted" => "#18181b"}}].each do |theme|
      @campaign.update!(body_blocks: @blocks.merge("theme" => theme))
      assert_match(/The footer is hard to read/, CampaignSendCheck.new(@campaign).problem, theme.to_s)
    end
  end

  test "checking the same blocks again asks the compiler nothing, also when they're wrong" do
    [text_block("<p>Hi {{ first_name }}</p>"), text_block("<p>{% if x %}</p>"), text_block("<p>x</p>").merge("style" => {"size" => 900})].each do |block|
      @campaign.body_blocks = with_blocks(block.merge("id" => "n#{SecureRandom.hex(4)}"))
      first = nil
      assert_equal ["compile"], compiler_calls { first = EmailBlocks.errors(@campaign) }
      assert_empty compiler_calls { assert_equal first, EmailBlocks.errors(@campaign) }
    end
  end

  test "a compiler that is down isn't remembered as a problem with the email" do
    @campaign.body_blocks = with_blocks(text_block("<p>#{SecureRandom.hex}</p>"))
    compiler_calls(-> { raise EmailBlocks::Worker::Unavailable, "down" }) { assert_raises(EmailBlocks::Worker::Unavailable) { EmailBlocks.errors(@campaign) } }
    assert_empty EmailBlocks.errors(@campaign)
  end

  test "a subject has a limit, and an old longer one can't slow the compiler" do
    refute @campaign.tap { |c| c.subject = "x" * 10_001 }.valid?
    @campaign.reload.update_column(:subject, "x" * 50_000)
    assert @campaign.reload.valid?
    assert_operator EmailBlocks.compile(@campaign).html[/<title>(.*?)<\/title>/m, 1].strip.size, :<=, 10_000
  end

  test "an email that can't be rendered for a test recipient is held back" do
    @campaign.update!(body_blocks: with_blocks(text_block("<p>#{"<em>" * 600}deep#{"</em>" * 600}</p>")))
    assert_equal [CampaignSendCheck::NOT_RENDERED], CampaignSendCheck.new(@campaign).problems
  end

  test "changing the Markdown of a block campaign is refused, not ignored" do
    assert_raises(ActiveRecord::RecordInvalid) { @campaign.update!(body_markdown: "New copy") }
  end

  test "merge tags can't put HTML in the email" do
    html = "<img src=x onerror=alert(1)>"
    encoded = CGI.escape(%("><img src=x onerror=alert(1)>"))
    {
      %({% raw %}{{ "#{html}" }}{% endraw %}) => /raw %} can't be used/,
      %({{ "#{html}" | raw }}) => /raw filter can't be used/,
      %({% cycle "#{html}" %}) => /cycle %} can't be used/,
      %({% echo "#{html}" %}) => /echo %} can't be used/,
      %({% liquid echo "#{html}" %}) => /can't be used/,
      %({{ "#{CGI.escape(html)}" | escape | url_decode }}) => /escape has to be the last filter/,
      %({{ {% if x %} #{html} {% endif %} }}) => /brace inside/,
      %({% if first_name %}{% unless plan %}{{ "#{html}" | raw }}{% endunless %}{% endif %}) => /raw filter/,
      %(<a href="https://a.example/%7B%7B #{encoded}|raw %7D%7D">x</a>) => /raw filter/
    }.each do |text, message|
      @campaign.body_blocks = with_blocks(text_block("<p>#{text}</p>"))
      refute @campaign.valid?, text
      assert_match message, @campaign.errors.full_messages.join, text
    end

    @campaign.update!(body_blocks: with_blocks(text_block(%(<p>{% capture x %}{{ "#{html}" }}{% endcapture %}{{ x }} {{ "#{html}" }} {{ "a & b" | escape }}</p>))))
    refute_includes render.html, "<img src=x"
    assert_includes render.html, "a &amp; b"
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
