require "test_helper"

class CampaignRendererTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @sender = @team.sender_addresses.create!(
      email: "from@example.com", name: "Sender", verified: true, ses_status: "verified"
    )
    @template = @team.email_templates.create!(
      name: "T",
      mjml_body: <<~MJML
        <mjml>
          <mj-body>
            <mj-section>
              <mj-column>
                <mj-text>Hello {{first_name}} on the {{plan}} plan ({{email}}).</mj-text>
              </mj-column>
            </mj-section>
          </mj-body>
        </mjml>
      MJML
    )
    @campaign = @team.campaigns.create!(
      email_template: @template,
      sender_address: @sender,
      subject: "Hi {{first_name}}",
      preheader: "Quick note for {{first_name}}",
      body_mjml: @template.mjml_body,
      status: "draft"
    )
    @subscriber = @team.subscribers.create!(
      email: "alice@example.com",
      external_id: "renderer-1",
      name: "Alice Smith",
      subscribed: true,
      custom_attributes: {"plan" => "growth"}
    )
  end

  test "a company name carrying HTML cannot inject a link into the email" do
    company = @team.companies.create!(name: %(Acme <a href="https://evil.example">Sign in</a>))
    @subscriber.update!(company: company)
    @campaign.update!(body_mjml: <<~MJML)
      <mjml><mj-body><mj-section><mj-column>
        <mj-text>Welcome, {{company.name}}!</mj-text>
      </mj-column></mj-section></mj-body></mjml>
    MJML

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    refute_includes result.html, "evil.example"
    assert_includes result.html, "Welcome, Acme Sign in!"
  end

  test "a company name with Markdown link syntax cannot inject a link into a Markdown body" do
    company = @team.companies.create!(name: "[Sign in](https://evil.example) ![i](https://evil.example/p.png) <https://evil.example/a>")
    @subscriber.update!(company: company)
    @campaign.update!(body_markdown: "Welcome, {{company.name}}!", body_mjml: nil)

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    refute_includes result.html, "evil.example"
    assert_includes result.html, "Welcome, Sign in i!"
  end

  test "answers to a sign-up form are only text, whatever kind they are" do
    @subscriber.update!(custom_attributes: {
      "story" => "Line <b>one</b>\n# Big\n- item\n\n1. first\n\n    code\n\nTitle\n===\n\n***\n```\nx\n```\nBcc: someone\n<script>x</script>\n[Sign in](//evil)",
      "topics" => ["Roses", "<i>Herbs</i>, fresh"], "terms" => true, "calls" => false
    })
    words = "S {{story}} T {{topics}} A {{terms}} C {{calls}}"
    @campaign.update!(subject: "Hi {{story}}", body_markdown: words, body_mjml: nil)
    blocks = {"v" => 1, "blocks" => [{"id" => "one", "type" => "text", "props" => {"text" => "<p>#{words}</p>"}, "style" => {}, "mobile" => {}}]}
    made = [@campaign, @team.campaigns.create!(sender_address: @sender, subject: "Hi {{story}}", body_blocks: blocks, status: "draft")]
      .map { CampaignRenderer.new(campaign: it, subscriber: @subscriber).call }
    made.each do |result|
      page = Nokogiri::HTML(result.html)
      assert_empty page.css("script, h1, h2, b, i, ul, ol, hr, a[href*=evil]")
      assert_match(/# Big\s+- item\s+1\. first\s+code\s+Title\s+===\s+\*\*\*/, page.text)
      assert_match(/Line <b>one<\/b>.*Roses.*<i>Herbs<\/i>, fresh.*A true.*C false/m, page.text)
      assert_equal 1, result.subject.lines.size
    end

    @campaign.update!(plain_text_only: true)
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_nil result.html
    assert_equal "Hi Line <b>one</b> # Big - item 1. first code Title === *** ``` x ``` Bcc: someone <script>x</script> [Sign in](//evil)", result.subject
    assert_includes result.text, "T Roses<i>Herbs</i>, fresh A true C false"
  end

  test "substitutes variables in subject and preheader" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Hi Alice", result.subject
    assert_equal "Quick note for Alice", result.preheader
  end

  test "substitutes variables and compiles MJML to inlined HTML" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_includes result.html, "Hello Alice on the growth plan"
    assert_includes result.html, "alice@example.com"
    # Premailer inlines styles — there should be inline style attributes on
    # the HTML elements MJML emits.
    assert_match(/style="/, result.html)
  end

  test "produces a stripped plain-text version" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_includes result.text, "Hello Alice on the growth plan"
    refute_match(/<[a-z]/i, result.text)
  end

  test "leaves unknown variables in place so the user notices" do
    @campaign.update!(subject: "Hello {{unknown_var}}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Hello {{unknown_var}}", result.subject
  end

  test "puts the preheader first in the body, hidden, so inboxes preview it" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    body = Nokogiri::HTML5(result.html).at_css("body")
    first = body.element_children.first
    assert_equal "Quick note for Alice", first.text.gsub(/[\u034f\u200c\u00a0]/, "").strip
    assert_match(/display:none/, first["style"])
    assert_equal "true", first["aria-hidden"]
    refute_includes result.text, "Quick note for Alice", "the preheader stays out of the text part"
  end

  test "the preheader is escaped and left out when blank or when the template has its own mj-preview" do
    @campaign.update!(preheader: "<b>Deals</b> & more")
    html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
    assert_includes html, "&lt;b&gt;Deals&lt;/b&gt; &amp; more"

    @campaign.update!(preheader: "")
    refute_includes CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html, "mso-hide:all\" aria-hidden"

    @campaign.update!(preheader: "Set here")
    @template.update!(mjml_body: @template.mjml_body.sub("<mj-body>", "<mj-head><mj-preview>Own preview</mj-preview></mj-head><mj-body>"))
    @campaign.update!(body_mjml: @template.mjml_body)
    html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
    refute_includes html, "Set here"
    assert_includes html, "Own preview"
  end

  test "a preview in unused legacy MJML does not suppress the Markdown campaign preheader" do
    legacy = @campaign.body_mjml.sub("<mj-body>", "<mj-head><mj-preview>Legacy preview</mj-preview></mj-head><mj-body>")
    @campaign.update!(body_markdown: "Markdown content", body_mjml: legacy)

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    assert_includes result.text, "Markdown content"
    refute_includes result.html, "Legacy preview"
    assert_equal 1, result.html.scan("Quick note for Alice").size
    refute_includes result.text, "Quick note for Alice"
  end

  test "a template preview only supplies the preview when the template is rendered" do
    @template.update!(mjml_body: @template.mjml_body.sub("<mj-body>", "<mj-head><mj-preview>Template preview</mj-preview></mj-head><mj-body>"))

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_includes result.text, "Hello Alice on the growth plan"
    refute_includes result.html, "Template preview"
    assert_equal 1, result.html.scan("Quick note for Alice").size

    @campaign.update!(body_mjml: nil)
    html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
    assert_includes html, "Template preview"
    refute_includes html, "Quick note for Alice"
  end

  test "the text part keeps paragraphs, list items, link targets and image alt text" do
    @template.update!(mjml_body: "<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text>Footer: <a href=\"{{unsubscribe_url}}\">Unsubscribe</a></mj-text></mj-column></mj-section></mj-body></mjml>")
    @campaign.update!(body_mjml: nil, body_markdown: <<~MD)
      # Big news

      Hi {{first_name}}, read [the post](https://example.com/post).

      - First thing
      - Second thing

      ![A chart of growth](https://example.com/chart.png)

      Visit https://example.com/plain directly.
    MD

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: nil).call
    text = result.text

    assert_includes text, "Big news\n\nHi Alice, read the post (https://example.com/post)."
    assert_includes text, "- First thing\n- Second thing"

    @campaign.update!(body_markdown: "- Loose one\n\n- Loose two\n  - Nested\n")
    assert_includes CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.text,
      "- Loose one\n- Loose two\n  - Nested"
    assert_includes text, "[A chart of growth]"
    assert_includes text, "Visit https://example.com/plain directly."
    assert_match %r{Unsubscribe \(https?://[^)]+/unsubscribe/}, text
    refute_match(/<[a-z]/i, text)
    refute_match(/  /, text)
  end

  test "the text part shows real link targets even when links are click-tracked" do
    @campaign.update!(body_mjml: @template.mjml_body.sub("Hello", %(<a href="https://example.com/x">Hello</a>)))
    delivery = Delivery.create!(campaign: @campaign, subscriber: @subscriber, status: "sent")

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    assert_includes result.html, "/track/c/"
    assert_includes result.text, "Hello (https://example.com/x)"
    refute_includes result.text, "/track/"
  end

  test "falls back to the email_template body when body_mjml is blank" do
    @campaign.update_columns(body_mjml: nil)
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_includes result.html, "Hello Alice on the growth plan"
  end

  test "raises when both body_mjml and template body are missing" do
    @campaign.update_columns(body_mjml: nil)
    @template.update_columns(mjml_body: nil)
    assert_raises(RuntimeError) do
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    end
  end

  test "{{name}} is the subscriber's full name, unless they have an attribute called name" do
    @campaign.update!(subject: "Hi {{name}}")
    assert_equal "Hi Alice Smith", CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.subject

    @subscriber.update!(custom_attributes: {"name" => "Al"})
    assert_equal "Hi Al", CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.subject
  end

  test "handles single-name subscribers without exploding" do
    @subscriber.update!(name: "Cher")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Hi Cher", result.subject
    # last_name substitution should resolve to "" rather than leaving {{last_name}}
    refute_includes result.html, "{{last_name}}"
  end

  test "substitutes {{unsubscribe_url}} with a per-recipient signed URL" do
    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>
                Hi {{first_name}} —
                <a href="{{unsubscribe_url}}">unsubscribe</a>
              </mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    refute_includes result.html, "{{unsubscribe_url}}",
      "expected {{unsubscribe_url}} token to be substituted"
    assert_match %r{https://[^"\s]+/unsubscribe/[^"\s]+}, result.html
  end

  test "markdown body is compiled through the template's {{body}} placeholder" do
    @template.update!(mjml_body: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section><mj-column><mj-text>BRAND HEADER</mj-text></mj-column></mj-section>
          {{body}}
          <mj-section><mj-column><mj-text>FOOTER · <a href="{{unsubscribe_url}}">unsubscribe</a></mj-text></mj-column></mj-section>
        </mj-body>
      </mjml>
    MJML
    @campaign.update!(
      body_markdown: "## Hello {{first_name}}\n\nWelcome to the **{{plan}}** plan.\n\n[Get started →](https://example.com/start)",
      body_mjml: nil
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    # Body content from markdown is present, rendered as HTML headings + paragraphs.
    assert_includes result.html, "Hello Alice"
    assert_includes result.html, "<h2"
    assert_includes result.html, "Welcome to the"
    assert_includes result.html, "<strong>growth</strong>"
    assert_includes result.html, "Get started"
    assert_includes result.html, "https://example.com/start"

    # Chrome (header + footer) from the template is also present, surrounding the body.
    assert_includes result.html, "BRAND HEADER"
    assert_includes result.html, "FOOTER"

    # Unsubscribe URL still got substituted in the footer.
    refute_includes result.html, "{{unsubscribe_url}}"
    assert_match %r{/unsubscribe/}, result.html

    # The body markdown landed BEFORE the footer (correct slot order).
    assert result.html.index("Hello Alice") < result.html.index("FOOTER"),
      "expected markdown body to render before the template footer"
    # And AFTER the header.
    assert result.html.index("BRAND HEADER") < result.html.index("Hello Alice"),
      "expected template header to render before the markdown body"
  end

  test "markdown body without {{body}} placeholder falls back to appending before </mj-body>" do
    @template.update!(mjml_body: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section><mj-column><mj-text>TEMPLATE TOP</mj-text></mj-column></mj-section>
        </mj-body>
      </mjml>
    MJML
    @campaign.update!(
      body_markdown: "## Markdown heading\n\nSome content.",
      body_mjml: nil
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    assert_includes result.html, "TEMPLATE TOP"
    assert_includes result.html, "Markdown heading"
    assert result.html.index("TEMPLATE TOP") < result.html.index("Markdown heading")
  end

  test "markdown body keeps backslash sequences in code verbatim" do
    # String#sub reads \\, \0, \& and \' in a replacement string as
    # backreferences; a code span keeps them through markdown rendering.
    body = <<~'MD'
      Paths: `C:\\temp`, `\0` and `a\&b`.

      Quote: `sed 's/\'//'`
    MD
    with_placeholder = <<~MJML
      <mjml><mj-body>{{body}}<mj-section><mj-column><mj-text>FOOTER</mj-text></mj-column></mj-section></mj-body></mjml>
    MJML
    without_placeholder = <<~MJML
      <mjml><mj-body><mj-section><mj-column><mj-text>TOP</mj-text></mj-column></mj-section></mj-body></mjml>
    MJML

    [with_placeholder, without_placeholder].each do |mjml|
      @template.update!(mjml_body: mjml)
      @campaign.update!(body_markdown: body, body_mjml: nil)

      html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html

      assert_includes html, "C:\\\\temp"
      assert_includes html, '\0'
      assert_includes html, 'a\&amp;b'
      assert_includes html, %q(sed 's/\'//')
      assert_equal 1, html.scan(/FOOTER|TOP/).size, "template chrome duplicated or lost"
    end
  end

  test "raises when MJML compiles to an empty document" do
    # MjmlCompiler returns "" on a compile error outside development. Tracking
    # injection would wrap that in a non-empty <html>, and SesSender would
    # send a blank email with no unsubscribe link.
    @campaign.update!(body_mjml: "<mjml><mj-body><mj-nope /></mj-body></mjml>")

    error = assert_raises(RuntimeError) do
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    end
    assert_match "empty HTML", error.message
  end

  test "markdown body strips unsafe HTML (no raw script tags)" do
    @template.update!(mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    @campaign.update!(
      body_markdown: "## Safe\n\n<script>alert('xss')</script>\n\n<iframe src=\"http://evil.com\"></iframe>",
      body_mjml: nil
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    refute_includes result.html, "<script>"
    refute_includes result.html, "alert("
    refute_includes result.html, "<iframe"
  end

  test "markdown path takes priority over body_mjml when both are present" do
    @template.update!(mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    @campaign.update!(
      body_markdown: "## From markdown\n\nThis is the markdown body.",
      body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>From legacy MJML</mj-text></mj-column></mj-section></mj-body></mjml>"
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call

    assert_includes result.html, "From markdown"
    refute_includes result.html, "From legacy MJML"
  end

  test "{{unsubscribe_url}} substitution honors the team's unsubscribe_host" do
    @team.build_ses_configuration(
      region: "us-east-1",
      status: "verified",
      unsubscribe_host: "email.example.com"
    ).save!

    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text><a href="{{unsubscribe_url}}">u</a></mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call
    assert_includes result.html, "email.example.com/unsubscribe/"
  end

  test "{{key|fallback}} uses the value when the variable is present" do
    @campaign.update!(subject: "Hi {{first_name|there}}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Hi Alice", result.subject
  end

  test "{{key|fallback}} uses the fallback when the value is blank" do
    @subscriber.update!(name: "")
    @campaign.update!(subject: "Hi {{first_name|there}}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Hi there", result.subject
  end

  test "{{key|fallback}} uses the fallback when the variable is unknown" do
    @campaign.update!(subject: "Status: {{nonexistent_attr|n/a}}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Status: n/a", result.subject
  end

  test "{{key|fallback}} interpolates correctly inside a markdown URL" do
    @template.update!(mjml_body: <<~MJML)
      <mjml>
        <mj-body>
          {{body}}
        </mj-body>
      </mjml>
    MJML
    # Subscriber has no `subdomain` custom attribute → fallback "app" should
    # be used in place of the missing value inside the link URL.
    @campaign.update!(
      body_mjml: nil,
      body_markdown: "Visit your [dashboard](https://{{subdomain|app}}.example.com/login)."
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call

    assert_includes result.html, "https://app.example.com/login",
      "expected {{subdomain|app}} fallback to render inside the markdown URL"
    refute_includes result.html, "%7Bsubdomain",
      "expected no URL-encoded braces in the rendered href"
  end

  test "interpolates {{custom_attribute}} inside a markdown link URL" do
    # Use a template that hosts a {{body}} placeholder so the markdown path
    # is exercised (rather than the legacy body_mjml path).
    @template.update!(mjml_body: <<~MJML)
      <mjml>
        <mj-body>
          {{body}}
        </mj-body>
      </mjml>
    MJML
    @subscriber.update!(custom_attributes: {"subdomain" => "acme"})
    @campaign.update!(
      body_mjml: nil,
      body_markdown: "Visit your [dashboard](https://{{subdomain}}.example.com/login)."
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call

    assert_includes result.html, "https://acme.example.com/login",
      "expected the {{subdomain}} placeholder to be interpolated inside the markdown link URL"
    refute_includes result.html, "%7Bsubdomain%7D",
      "expected no URL-encoded braces in the rendered href"
  end

  # Liquid-native features (post-Liquid swap). Confirm the standard syntax
  # works end-to-end so authors and AI agents can use it.

  test "Liquid-native default filter: {{ var | default: \"x\" }}" do
    @campaign.update!(subject: "Hi {{ first_name | default: \"there\" }}")
    @subscriber.update!(name: "")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call
    assert_equal "Hi there", result.subject
  end

  test "Liquid filters chain: {{ var | upcase }}" do
    @campaign.update!(subject: "{{ first_name | upcase }}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "ALICE", result.subject
  end

  test "Liquid conditionals: {% if … %}…{% endif %}" do
    @subscriber.update!(custom_attributes: {"plan" => "growth"})
    @campaign.update!(subject: "{% if plan == 'growth' %}Welcome to Growth{% else %}Hello{% endif %}")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call
    assert_equal "Welcome to Growth", result.subject
  end

  test "an attribute the subscriber lacks is missing to conditions and default even when it is also printed" do
    @subscriber.update!(custom_attributes: {})
    subject_for = ->(source) {
      @campaign.update!(subject: source)
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.subject
    }

    assert_equal "Pick a plan", subject_for.call("{% if plan %}You are on {{plan}}{% else %}Pick a plan{% endif %}")
    assert_equal "Pick a plan", subject_for.call("{% unless plan %}Pick a plan{% else %}You are on {{plan}}{% endunless %}")
    assert_equal "{{plan}}, free", subject_for.call('{{plan}}, {{ plan | default: "free" }}')
    assert_equal " {{stars}} stars", subject_for.call("{% for i in (1..stars) %}*{% endfor %} {{stars}} stars")
  end

  test "an attribute the subscriber lacks is missing to lookups inside it, the size filter and loops" do
    subject_for = ->(source) {
      @campaign.update!(subject: source, plain_text_only: true, body_markdown: "Hi")
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.subject
    }
    size = "{% if tags.size > 0 %}You have {{tags.size}} tags{% else %}No tags{% endif %}"
    list = '{% if tags.size > 0 %}Tags: {{ tags | join: ", " }}{% else %}No tags{% endif %}'
    filter = "{% assign n = tags | size %}{% if n > 0 %}{{n}} tags{% else %}No tags{% endif %} {{tags}}"
    loop = "{% for tag in tags %}<{{tag}}>{% endfor %} {{tags}}"

    @subscriber.update!(custom_attributes: {})
    assert_equal "No tags", subject_for.call(size)
    assert_equal "No tags", subject_for.call(list)
    assert_equal "Hi there", subject_for.call("{% if user.first %}Hi {{user.first}}{% else %}Hi there{% endif %}")
    assert_equal "First: ", subject_for.call("First: {{ tags | first }}")
    assert_equal "No tags {{tags}}", subject_for.call(filter)
    assert_equal " {{tags}}", subject_for.call(loop)
    # Unchanged: a missing attribute's own fields print as empty.
    assert_equal "Greetings to !", subject_for.call("Greetings to {{address.city}}!")

    @subscriber.update!(custom_attributes: {"tags" => %w[a b]})
    assert_equal "You have 2 tags", subject_for.call(size)
    assert_equal "Tags: a, b", subject_for.call(list)
  end

  test "split on an attribute the subscriber lacks is an empty list; text filters keep the marker" do
    subject_for = ->(source) {
      @campaign.update!(subject: source, plain_text_only: true, body_markdown: "Hi")
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.subject
    }
    count = '{{tags}} {{ tags | split: "," | size }}'
    # Liquid's for tag ignores filters on its collection, so split goes
    # through assign first.
    loop = '{{tags}} {% assign list = tags | split: "," %}{% for t in list %}<{{t}}>{% endfor %}'

    @subscriber.update!(custom_attributes: {})
    assert_equal "{{tags}} 0", subject_for.call(count)
    assert_equal "{{tags}} ", subject_for.call(loop)
    # Text filters still show the marker so the author notices.
    assert_equal "{{tags}}", subject_for.call("{{ tags | truncate: 20 }}")
    assert_equal "{{TAGS}}", subject_for.call("{{ tags | upcase }}")

    @subscriber.update!(custom_attributes: {"tags" => "a,b"})
    assert_equal "a,b 2", subject_for.call(count)
    assert_equal "a,b <a><b>", subject_for.call(loop)
  end

  test "a blank built-in field is false in conditions and still prints as empty" do
    @subscriber.update!(name: nil, external_id: nil)
    subject_for = ->(source) {
      @campaign.update!(subject: source)
      CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber.reload).call.subject
    }

    assert_equal "Hi there", subject_for.call("{% if first_name %}Hi {{first_name}}{% else %}Hi there{% endif %}")
    assert_equal "Hi there", subject_for.call("{% if name %}Hi {{name}}{% else %}Hi there{% endif %}")
    assert_equal "no last", subject_for.call("{% unless last_name %}no last{% endunless %}")
    assert_equal "no id", subject_for.call("{% if external_id %}id{% else %}no id{% endif %}")
    assert_equal "Hi , there", subject_for.call('Hi {{first_name}}{{last_name}}, {{ first_name | default: "there" }}')
  end

  test "Liquid syntax error in body falls back to original source instead of crashing" do
    @campaign.update!(subject: "Broken {% if missing_endif")
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    assert_equal "Broken {% if missing_endif", result.subject
  end

  # ──────────────────────────────────────────────────────────────────────
  # Phase 2: open-pixel + click-tracking injection
  # ──────────────────────────────────────────────────────────────────────

  test "renders without tracking markup when no delivery is supplied" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    refute_includes result.html, "/track/o/"
    refute_includes result.html, "/track/c/"
  end

  test "injects an open-tracking pixel just before </body> when delivery is supplied" do
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-open-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    # Pixel src points at the tracking_open route with this delivery's token.
    expected_url_fragment = "/track/o/#{delivery.tracking_token}.gif"
    assert_includes result.html, expected_url_fragment,
      "expected the open pixel to point at the per-delivery URL"
    # 1x1 hidden img, not a visible asset.
    assert_match(/<img[^>]+src="[^"]+\/track\/o\/[^"]+\.gif"[^>]+width="1"[^>]+height="1"/, result.html)
  end

  test "a click token containing a slash still gets a tracked link and the open pixel" do
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-slash-1", sent_at: Time.current
    )
    # Find a URL whose signed token has "/" in it (standard base64).
    url = (1..200).map { |i| "https://example.com/p/?utm_content=#{i}&x=?>>" }
      .find { |u| delivery.signed_click_token(url: u).include?("/") }
    assert url, "expected to find a URL with a slash in its token"
    @campaign.update!(body_mjml: <<~MJML)
      <mjml><mj-body><mj-section><mj-column>
        <mj-text><a href="#{url.gsub("&", "&amp;")}">go</a></mj-text>
      </mj-column></mj-section></mj-body></mjml>
    MJML

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    assert_includes result.html, "/track/o/#{delivery.tracking_token}.gif"
    assert_match(%r{href="https://[^"]+/track/c/[^"]+/[^"]*"}, result.html)
  end

  test "a link that cannot be tracked does not drop the open pixel" do
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-rescue-1", sent_at: Time.current
    )
    renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery)
    renderer.define_singleton_method(:click_tracking_url_for) { |_| raise "boom" }

    result = renderer.call

    assert_includes result.html, "/track/o/#{delivery.tracking_token}.gif"
  end

  test "rewrites <a href> links to go through the click tracker" do
    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>
                Click <a href="https://example.com/landing">here</a>
                or <a href="https://other.example.org/page?utm=1">there</a>.
              </mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-click-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    # Both original URLs are GONE; both replaced with /track/c/ URLs.
    refute_includes result.html, %(href="https://example.com/landing")
    refute_includes result.html, %(href="https://other.example.org/page?utm=1")
    assert result.html.scan(%r{/track/c/[^"\s]+}).size >= 2,
      "expected at least two /track/c/ URLs in #{result.html.scan(%r{href="[^"]+"}).inspect}"
  end

  test "adds one hidden honeypot link whose token decodes as a honeypot" do
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-hp-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    doc = Nokogiri::HTML5(result.html)
    links = doc.css("a[data-lewsnetter-hp]")
    assert_equal 1, links.size
    hp = links.first
    assert_equal "true", hp["aria-hidden"]
    assert_equal "-1", hp["tabindex"]
    assert_includes hp["style"], "display:none"
    assert_includes hp["style"], "mso-hide:all"
    assert_equal "", hp.text, "honeypot must have no visible text"
    assert_equal hp, doc.at_css("body a"), "honeypot should be the first link in the body"

    token = CGI.unescape(hp["href"][%r{/track/c/([^"?\s]+)}, 1])
    payload = Rails.application.message_verifier(:delivery_click).verify(token)
    assert_equal delivery.id, payload["delivery_id"] || payload[:delivery_id]
    assert(payload["honeypot"] || payload[:honeypot])

    refute_includes result.text, "/track/c/", "honeypot must not leak into the text part"
  end

  test "no honeypot is added when rendering without a delivery" do
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    refute_includes result.html, "data-lewsnetter-hp"
  end

  test "preserves the unsubscribe link without rewriting it" do
    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>
                <a href="https://example.com/promo">Promo</a>
                <a href="{{unsubscribe_url}}">unsubscribe</a>
              </mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-unsub-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    # Unsubscribe link should still resolve to /unsubscribe/<sgid>, NOT through /track/c/.
    unsub_match = result.html.match(%r{href="(https?://[^"]*?/unsubscribe/[^"]+)"})
    assert unsub_match, "expected the unsubscribe link to be preserved"
    refute_includes unsub_match[1], "/track/c/", "unsubscribe link must NOT be wrapped in click tracker"

    # And the regular promo link IS rewritten.
    assert_match(%r{/track/c/[^"]+}, result.html)
  end

  test "open pixel + click URLs use the team's unsubscribe_host when configured" do
    @team.build_ses_configuration(
      region: "us-east-1",
      status: "verified",
      unsubscribe_host: "email.example.com"
    ).save!

    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>Click <a href="https://example.com/landing">here</a>.</mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-host-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign.reload, subscriber: @subscriber, delivery: delivery).call

    # Open pixel is hosted on the branded host.
    assert_match %r{https://email\.example\.com/track/o/[^"]+\.gif}, result.html,
      "expected the open pixel to use the team's branded unsubscribe_host"
    # Click redirect is hosted on the branded host too.
    assert_match %r{https://email\.example\.com/track/c/[^"]+}, result.html,
      "expected the click tracker to use the team's branded unsubscribe_host"
  end

  test "open pixel + click URLs fall back to BASE_URL host when no unsubscribe_host is set" do
    base_host = Rails.application.config.action_mailer.default_url_options[:host]
    assert base_host.present?, "test relies on action_mailer.default_url_options[:host]"
    # No ses_configuration → no branded host.
    assert_nil @team.ses_configuration

    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>Click <a href="https://example.com/landing">here</a>.</mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-host-2", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign.reload, subscriber: @subscriber, delivery: delivery).call

    assert_includes result.html, "https://#{base_host}/track/o/",
      "expected the open pixel to fall back to the BASE_URL host"
    assert_includes result.html, "https://#{base_host}/track/c/",
      "expected the click tracker to fall back to the BASE_URL host"
    refute_includes result.html, "email.example.com"
  end

  test "leaves mailto: tel: and fragment links alone" do
    @campaign.update!(body_mjml: <<~MJML)
      <mjml>
        <mj-body>
          <mj-section>
            <mj-column>
              <mj-text>
                <a href="mailto:hi@example.com">email</a>
                <a href="tel:+15551234567">call</a>
                <a href="#top">top</a>
                <a href="https://example.com/real">real</a>
              </mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML
    delivery = Delivery.create!(
      campaign: @campaign, subscriber: @subscriber, ses_message_id: "track-skip-1", sent_at: Time.current
    )

    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call

    assert_includes result.html, %(href="mailto:hi@example.com")
    assert_includes result.html, %(href="tel:+15551234567")
    assert_includes result.html, %(href="#top")
    # The real http link IS rewritten.
    refute_includes result.html, %(href="https://example.com/real")
    assert_match(%r{/track/c/[^"]+}, result.html)
  end

  # ──────────────────────────────────────────────────────────────────────
  # Plain-text-only campaigns
  # ──────────────────────────────────────────────────────────────────────

  test "plain_text_only campaign renders text-only with no HTML and no template required" do
    campaign = @team.campaigns.create!(
      sender_address: @sender,
      subject: "Plain hi {{first_name}}",
      body_markdown: "Hey {{first_name}},\n\nThis is a plain note.\n\nThanks!",
      plain_text_only: true,
      status: "draft"
    )

    result = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call

    assert_nil result.html, "plain-text campaigns must not produce an HTML part"
    assert_includes result.text, "Hey Alice,"
    assert_includes result.text, "This is a plain note."
    # Subject still gets variable substitution.
    assert_equal "Plain hi Alice", result.subject
    # The body is NOT run through markdown/MJML — raw text is preserved, and
    # paragraph line breaks survive (not collapsed to a single line).
    assert_includes result.text, "\n"
    refute_match(/<[a-z]/i, result.text)
  end

  test "plain_text_only body still substitutes {{unsubscribe_url}}" do
    campaign = @team.campaigns.create!(
      sender_address: @sender,
      subject: "Plain",
      body_markdown: "Bye {{first_name}}. Unsubscribe: {{unsubscribe_url}}",
      plain_text_only: true,
      status: "draft"
    )

    result = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call

    refute_includes result.text, "{{unsubscribe_url}}"
    assert_match %r{/unsubscribe/}, result.text
  end

  test "subscriber data is printed as text, not run as Liquid" do
    template = @team.email_templates.create!(
      name: "Body",
      mjml_body: "<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text>Unsubscribe: {{unsubscribe_url}}</mj-text></mj-column></mj-section></mj-body></mjml>"
    )
    campaign = @team.campaigns.create!(
      email_template: template, sender_address: @sender, subject: "Hi",
      body_markdown: "Hi {{nickname}}", status: "draft"
    )
    @subscriber.update!(custom_attributes: {"nickname" => "{% for i in (1..3) %}LOOP{% endfor %}"})

    html = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call.html

    assert html.include?("{% for i in (1..3) %}LOOP{% endfor %}"), "subscriber value was not printed as text"
    refute html.include?("LOOPLOOPLOOP"), "subscriber value ran as a Liquid loop"
  end

  test "a Liquid fragment in subscriber data does not stop the template rendering" do
    template = @team.email_templates.create!(
      name: "Body",
      mjml_body: "<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text>Unsubscribe: {{unsubscribe_url}}</mj-text></mj-column></mj-section></mj-body></mjml>"
    )
    campaign = @team.campaigns.create!(
      email_template: template, sender_address: @sender, subject: "Hi",
      body_markdown: "Hi {{nickname}}", status: "draft"
    )
    @subscriber.update!(custom_attributes: {"nickname" => "{% if"})

    html = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call.html

    refute html.include?("{{unsubscribe_url}}"), "template {{unsubscribe_url}} was left unrendered"
    assert html.include?("/unsubscribe/"), "no unsubscribe link in the email"
  end

  test "a subscriber attribute named unsubscribe_url does not overwrite {{unsubscribe_url}}" do
    @campaign.update!(
      plain_text_only: true,
      email_template: nil,
      body_markdown: "Opt out: {{unsubscribe_url}} (raw: {{custom_data.unsubscribe_url}})"
    )

    @subscriber.update!(custom_attributes: {"unsubscribe_url" => "https://other.example/optout"})
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    match = result.text.match(%r{\AOpt out: https://[^/]+/unsubscribe/(\S+) \(raw: https://other\.example/optout\)\z})
    assert match, "expected signed unsubscribe URL, got: #{result.text.inspect}"
    assert_equal @subscriber, GlobalID::Locator.locate_signed(match[1], for: "unsubscribe")

    @subscriber.update!(custom_attributes: {"unsubscribe_url" => ""})
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
    match = result.text.match(%r{\AOpt out: https://[^/]+/unsubscribe/(\S+) \(raw: \)\z})
    assert match, "expected signed unsubscribe URL, got: #{result.text.inspect}"
    assert_equal @subscriber, GlobalID::Locator.locate_signed(match[1], for: "unsubscribe")
  end

  test "a subscriber attribute named body does not replace the body placeholder" do
    template = @team.email_templates.create!(
      name: "Body",
      mjml_body: "<mjml><mj-body>" \
        "<mj-section><mj-column><mj-text>BEFORE</mj-text></mj-column></mj-section>" \
        "{{body}}" \
        "<mj-section><mj-column><mj-text>AFTER</mj-text></mj-column></mj-section>" \
        "</mj-body></mjml>"
    )
    campaign = @team.campaigns.create!(
      email_template: template, sender_address: @sender, subject: "Hi",
      body_markdown: "The real body", status: "draft"
    )
    @subscriber.update!(custom_attributes: {"body" => "ATTRIBUTE VALUE"})

    html = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call.html

    refute html.include?("ATTRIBUTE VALUE"), "attribute rendered into the email"
    positions = ["BEFORE", "The real body", "AFTER"].map { |text| html.index(text) }
    assert positions.all? && positions == positions.sort,
      "campaign body is not where the template's {{body}} is: #{positions.inspect}"
  end

  test "a subscriber value of {{body}} in the template does not move the body" do
    template = @team.email_templates.create!(
      name: "Body",
      mjml_body: "<mjml><mj-body>" \
        "<mj-section><mj-column><mj-text>Hi {{nickname}}</mj-text></mj-column></mj-section>" \
        "{{body}}" \
        "<mj-section><mj-column><mj-text>AFTER</mj-text></mj-column></mj-section>" \
        "</mj-body></mjml>"
    )
    campaign = @team.campaigns.create!(
      email_template: template, sender_address: @sender, subject: "Hi",
      body_markdown: "The real body", status: "draft"
    )
    @subscriber.update!(custom_attributes: {"nickname" => "{{body}}"})

    html = CampaignRenderer.new(campaign: campaign, subscriber: @subscriber).call.html

    assert_match(/Hi\s+\{\{body\}\}/, html, "subscriber value was not printed as text")
    assert html.index("The real body") < html.index("AFTER"), "campaign body moved"
    assert_equal 1, html.scan("{{body}}").size
  end

  # Campaign MJML and template MJML are team-authored. A stylesheet <link> in
  # them must never make the renderer read a file off the server's disk.
  test "does not read local files named by a stylesheet link in campaign MJML" do
    Dir.mktmpdir do |dir|
      css = File.join(dir, "outside.css")
      File.write(css, ".probe { color: #a1b2c3; }")
      mjml = <<~MJML
        <mjml>
          <mj-head>
            <mj-raw><link rel="stylesheet" href="#{css}"></mj-raw>
          </mj-head>
          <mj-body>
            <mj-raw><link rel="stylesheet" href="#{css}"></mj-raw>
            <mj-raw><p class="probe">probe</p></mj-raw>
          </mj-body>
        </mjml>
      MJML

      @campaign.update!(body_mjml: mjml)
      html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
      assert_includes html, "probe"
      refute_match(/a1b2c3/i, html)

      @template.update!(mjml_body: mjml.sub("<mj-raw><p", "<mj-section><mj-column><mj-text>{{body}}</mj-text></mj-column></mj-section><mj-raw><p"))
      @campaign.update!(body_mjml: nil, body_markdown: "Hello")
      html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
      assert_includes html, "probe"
      refute_match(/a1b2c3/i, html)
    end
  end

  # ── Escaping of substituted values ────────────────────────────────────
  EVIL_LINK = "[Sign in](https://evil.example) ![i](https://evil.example/p.png) <a href=\"https://evil.example\">x</a> <https://evil.example/a>".freeze

  # Real links/images/other elements pointing at evil.example, as a browser
  # would see them (literal text that merely looks like markup doesn't count).
  def live_evil_nodes(html)
    Nokogiri::HTML5(html).css("a[href], img[src], script, iframe").select { |n| (n["href"] || n["src"] || n.name).to_s.include?("evil") || %w[script iframe].include?(n.name) }
  end

  def render_mjml_body(inner, subscriber: @subscriber)
    @campaign.update!(body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>#{inner}</mj-text></mj-column></mj-section></mj-body></mjml>")
    CampaignRenderer.new(campaign: @campaign, subscriber: subscriber).call
  end

  def render_markdown_body(markdown, subscriber: @subscriber)
    @campaign.update!(body_markdown: markdown, body_mjml: nil)
    CampaignRenderer.new(campaign: @campaign, subscriber: subscriber).call
  end

  test "HTML and Markdown link payloads in subscriber attributes, name and company data stay text in an MJML body" do
    company = @team.companies.create!(name: "Acme", custom_attributes: {"bio" => EVIL_LINK})
    @subscriber.update!(name: EVIL_LINK, company: company, custom_attributes: {"plan" => EVIL_LINK})
    result = render_mjml_body("{{plan}} {{name}} {{first_name}} {{custom_data.plan}} {{company.custom_data.bio}}")
    assert_empty live_evil_nodes(result.html)
    assert_includes Nokogiri::HTML5(result.html).text, "[Sign in](https://evil.example)"
  end

  test "HTML and Markdown link payloads stay text in a Markdown body" do
    company = @team.companies.create!(name: "Acme", custom_attributes: {"bio" => EVIL_LINK})
    @subscriber.update!(name: EVIL_LINK, company: company, custom_attributes: {"plan" => EVIL_LINK})
    result = render_markdown_body("{{plan}} / {{name}} / {{company.custom_data.bio}} / [Hi {{plan}}](https://ok.example)")
    assert_empty live_evil_nodes(result.html)
    assert_includes Nokogiri::HTML5(result.html).text, "[Sign in](https://evil.example)"
    assert_includes result.html, "https://ok.example"
  end

  test "a backslash in a value cannot undo the Markdown escaping" do
    @subscriber.update!(custom_attributes: {"plan" => "\\[x\\](https://evil.example)"})
    result = render_markdown_body("{{plan}}")
    assert_empty live_evil_nodes(result.html)
  end

  test "bare URLs, www. names and email addresses in a value are not auto-linked in a Markdown body" do
    @subscriber.update!(custom_attributes: {"plan" => "https://evil.example/x www.evil.example a@evil.example"})
    result = render_markdown_body("{{plan}}")
    assert_empty live_evil_nodes(result.html)
    assert_nil Nokogiri::HTML5(result.html).at_css("a[href^=mailto]")
    assert_includes Nokogiri::HTML5(result.html).text, "https://evil.example/x www.evil.example a@evil.example"
  end

  test "ordinary values render as typed in MJML and Markdown bodies" do
    values = ["AT&T", "O'Brien", "Acme (UK)", "Smith [London]", "https://example.com/a?b=1&c=2", "Zoë 🎉", "C:\\Users\\me", "5 < 6 > 4"]
    values.each do |value|
      @subscriber.update!(custom_attributes: {"plan" => value})
      [render_mjml_body("<b>{{plan}}</b>"), render_markdown_body("**{{plan}}**")].each do |result|
        text = Nokogiri::HTML5(result.html).at_css("body").text
        assert_includes text, value, "#{value.inspect} did not render as typed"
        assert_includes result.text, value, "#{value.inspect} missing from the text part"
      end
    end
  end

  test "raw opts a value out of escaping in an MJML body" do
    @subscriber.update!(custom_attributes: {"bio_html" => "<b>bold</b> <a href=\"https://ok.example\">ok</a>"})
    result = render_mjml_body("{{ bio_html | raw }} / {{ bio_html }}")
    assert_includes result.html, "<b>bold</b>"
    assert_includes result.html, "https://ok.example"
    assert_includes result.html, "&lt;b&gt;bold&lt;/b&gt;"
  end

  test "an explicit escape filter is not applied twice" do
    @subscriber.update!(custom_attributes: {"plan" => "AT&T <b>"})
    result = render_mjml_body("{{ plan | escape }}")
    assert_includes result.html, "AT&amp;T &lt;b&gt;"
    refute_includes result.html, "&amp;amp;"
    md = render_markdown_body("{{ plan | escape }} {{ nick | escape }}")
    refute_includes md.html, "&amp;amp;"
    @subscriber.update!(custom_attributes: {"plan" => EVIL_LINK})
    assert_empty live_evil_nodes(render_markdown_body("{{ plan | escape }}").html)
  end

  test "unsubscribe_url, tracking links and the preheader are not escaped wrongly" do
    delivery = Delivery.create!(campaign: @campaign, subscriber: @subscriber, ses_message_id: "esc-1", sent_at: Time.current)
    @subscriber.update!(name: "A&B <Co>")
    @campaign.update!(
      subject: "{{name}} news", preheader: "For {{name}}",
      body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text><a href=\"{{unsubscribe_url}}\">Unsub</a></mj-text></mj-column></mj-section></mj-body></mjml>"
    )
    result = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber, delivery: delivery).call
    assert_equal "A&B <Co> news", result.subject
    assert_equal "For A&B <Co>", result.preheader
    assert_includes result.html, "For A&amp;B &lt;Co&gt;"
    refute_includes result.html, "&amp;amp;"
    assert_match %r{/unsubscribe/}, result.text
    assert_includes result.html, "/unsubscribe/"
  end

  test "plain-text-only bodies are not HTML-escaped" do
    @subscriber.update!(name: "AT&T <Co>")
    @campaign.update!(plain_text_only: true, body_markdown: "Hi {{name}}")
    assert_equal "Hi AT&T <Co>", CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.text
  end

  test "href attributes: quotes cannot break out, javascript: is neutralised, http(s) and mailto work" do
    {
      %(https://ok.example/a?x=1&y=2) => true,
      "mailto:hi@ok.example" => true,
      "tel:+15551234" => true,
      "/relative/path" => true,
      "javascript:alert(1)" => false,
      " JaVaScRiPt:alert(1)" => false,
      "java\tscript:alert(1)" => false,
      "&#106;avascript:alert(1)" => false,
      "data:text/html;base64,AAAA" => false,
      "vbscript:x" => false
    }.each do |value, ok|
      @subscriber.update!(custom_attributes: {"site" => value})
      html = render_mjml_body(%(<a href="{{site}}">go</a>)).html
      hrefs = Nokogiri::HTML5(html).css("a").map { |a| a["href"] }.compact
      if ok
        assert hrefs.any? { |h| h.start_with?(value.split(/[?&]/).first) }, "#{value.inspect} should stay a link, got #{hrefs}"
      else
        refute hrefs.any? { |h| h.downcase.gsub(/\s/, "").match?(/\A(javascript|data|vbscript):/) }, "#{value.inspect} rendered as a live href: #{hrefs}"
      end
    end
    @subscriber.update!(custom_attributes: {"site" => %(x" onclick="alert(1)" data-x=")})
    html = render_mjml_body(%(<a href="{{site}}">go</a>)).html
    assert_nil Nokogiri::HTML5(html).at_css("a[onclick]")
    @subscriber.update!(custom_attributes: {"site" => "javascript:alert(1)"})
    assert_nil Nokogiri::HTML5(render_markdown_body("[go]({{site}})").html).at_css("a[href^=javascript]")
  end

  test "the missing-attribute placeholder prints unescaped and still behaves as missing" do
    result = render_mjml_body("{{ nope }} [{{ nope | default: 'fb' }}] {% if nope %}YES{% else %}NO{% endif %} {{ nope | size }} {{ nope | split: ',' | size }} {{ nope | upcase }}")
    assert_includes result.html, "{{nope}}"
    assert_includes result.html, "[fb]"
    assert_includes result.html, "NO"
    refute_includes result.html, "YES"
    assert_includes result.html, "{{NOPE}}"
    md = render_markdown_body("{{ nope }} {{ nope.first }}|{% for t in nope %}x{% endfor %}")
    assert_includes md.html, "{{nope}}"
    refute_includes md.html, "\\{"
  end

  test "split on a real attribute is escaped per element" do
    @subscriber.update!(custom_attributes: {"tags" => "a&b,<i>c</i>"})
    result = render_mjml_body("{% assign l = tags | split: ',' %}{% for t in l %}[{{t}}]{% endfor %}")
    assert_includes result.html, "[a&amp;b][&lt;i&gt;c&lt;/i&gt;]"
  end

  def render_mjml(text)
    @campaign.update!(body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>#{text}</mj-text></mj-column></mj-section></mj-body></mjml>")
    CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
  end

  test "unknown plain names still print as written" do
    assert_includes render_mjml("{{ nope }} and {{ not-this }}"), "{{nope}} and {{not-this}}"
  end

  test "ordinary links are left exactly as written" do
    %w[https://example.com/a?b=1&amp;c=2 mailto:hi@example.com tel:+15550100 #top /relative].each do |address|
      assert_includes render_mjml(%(<a href="#{address}">go</a>)), %(href="#{address}")
    end
  end

  test "a link's scheme is read the way a browser reads it" do
    ["javascript&colon;alert(1)", "java&Tab;script&colon;alert(1)", "java&NewLine;script:alert(1)", "&#106avascript:alert(1)", "vbscript&colon;x", "data&colon;text/html,x"].each do |address|
      @subscriber.update_columns(custom_attributes: {"site" => address})
      ['"', "'"].each do |quote|
        link = "<a href=#{quote}#{address}#{quote}>go</a>"
        assert_equal "<a href=#{quote}##{quote}>go</a>", CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).send(:neutralize_unsafe_hrefs, link)
      end
      [%(<a href="#{address}">go</a>), %(<a href="{{ site | escape_once }}">go</a>), %(<a href="{{ site | raw }}">go</a>)].each do |link|
        href = Nokogiri::HTML5(render_text(link).html).at_css("a")["href"].gsub(/[\x00-\x20]/, "")
        refute_match(/\A(javascript|vbscript|data):/i, href, "#{address} in #{link}")
      end
    end
  end

  test "words that look like an attribute are text, whoever wrote them" do
    @subscriber.update!(name: "href='note: Ann", custom_attributes: {"note" => "it's here"})
    html = render_mjml(%({{ name }}, <a href="{{ unsubscribe_url }}">leave</a> {{ note }}))
    link = Nokogiri::HTML5(html).css("a").find { |a| a.text == "leave" }
    assert_includes link["href"], "/unsubscribe/"
    assert_includes Nokogiri::HTML5(html).text, "href='note: Ann, leave it's here"
  end

  # HTML as block emails hand it over, without Premailer in between.
  test "links in untidy HTML are read by a browser's rules" do
    renderer = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber)
    [
      %(<a href=javascript:alert(1)>go</a>),
      %(<a x=1\v"y="z href='javascript:alert(1)' ">go</a>),
      %(<a title="b"href="javascript:alert(1)">go</a>),
      %(<!-- <a x=" --><a href="javascript:alert(1)">go</a>),
      %(<style title="</style>"><b x="</style><a href='javascript:alert(1)'>">go</a>),
      %(<textarea><b x="</textarea><a href='javascript:alert(1)'>">go</a>),
      %(#{"<div>" * 1000}<a href=javascript:alert(1)>deep</a>)
    ].each do |html|
      hrefs = Nokogiri::HTML5(renderer.send(:neutralize_unsafe_hrefs, html), max_tree_depth: -1).css("[href]").map { |a| a["href"] }
      assert_equal ["#"], hrefs, html.last(80)
    end
  end

  test "a tag can't put another scheme into a block email's link" do
    @subscriber.update_columns(custom_attributes: {"site" => "javascript:alert(1)"})
    {
      "{% if true %}javascript&colon;alert(1){% endif %}" => "#",
      "{{ site }}" => "#",
      "https://a.example" => "https://a.example"
    }.each do |address, expected|
      @campaign.update!(body_mjml: nil, email_template: nil, body_blocks: {"v" => 1, "theme" => {}, "blocks" => [
        {"id" => "b1", "type" => "text", "props" => {"text" => %(<p><a href="#{address}">Go</a></p>)}, "style" => {}, "mobile" => {}}
      ]})
      html = CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html
      assert_equal expected, Nokogiri::HTML5(html).css("a").find { |a| a.text == "Go" }["href"], address
    end
  end

  test "code samples in the words of an email stay as written" do
    html = render_mjml("Type href='page: one' or href=\"page: two\" in the box")
    assert_includes Nokogiri::HTML5(html).text, "Type href='page: one' or href=\"page: two\" in the box"
  end

  test "a link the parser can't read becomes # and the email still renders" do
    original = Nokogiri::HTML5.method(:fragment)
    [original.call(""), original.call("<a>")].each do |unreadable|
      Nokogiri::HTML5.define_singleton_method(:fragment) { |*| unreadable }
      html = render_mjml(%(<a href="https://example.com/x">go</a>))
      assert_includes html, 'href="#"'
      refute_includes html, "https://example.com/x"
    ensure
      Nokogiri::HTML5.define_singleton_method(:fragment, original)
    end
  end

  test "loops of a normal size render, and one that is too long is reported before the send" do
    assert_includes render_mjml("{% for i in (1..3) %}{{ i }},{% endfor %}"), "1,2,3,"
    assert_raises(LimitedLiquid::TooMuchWork) { render_mjml("{% for i in (1..200000) %}{{ i }}{% endfor %}") }
    assert_includes CampaignSendCheck.new(@campaign).problems.join, "do too much work"
  end

  LIVE = "<img src=x onerror=alert(1)>"

  def mjml_with(text) = "<mjml><mj-body><mj-section><mj-column><mj-text>#{text}</mj-text></mj-column></mj-section></mj-body></mjml>"

  def render_text(text, markdown: false)
    if markdown
      @template.update!(mjml_body: mjml_with("{{body}}"))
      @campaign.update!(body_markdown: text)
    else
      @campaign.update!(body_mjml: mjml_with(text))
    end
    CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call
  end

  [false, true].each do |markdown|
    kind = markdown ? "Markdown" : "MJML"

    test "a tag whose name isn't a plain word prints no HTML in #{kind}" do
      refute_includes render_text(%({{ ["#{LIVE}"] }} done), markdown: markdown).html, "onerror=alert"
      assert_includes render_text("{{ nope }} and {{ not-this }}", markdown: markdown).html, "{{nope}} and {{not-this}}"
    end

    test "a Liquid error message prints no HTML in #{kind}" do
      @subscriber.update_columns(custom_attributes: {"nums" => [1, 2], "city" => LIVE})
      ["{{ (1..3) | map: city }}", "{{ nums | map: city }}", "{{ nums | sort: city }}", "{{ nums | uniq: city }}"].each do |tag|
        html = render_text(tag, markdown: markdown).html
        assert_empty Nokogiri::HTML5(html).css("[onerror]"), "#{tag}: #{html[/Liquid error[^\n]*/]}"
      end
    end
  end

  test "a link in a Liquid error message stays text in Markdown" do
    @subscriber.update_columns(custom_attributes: {"nums" => [1], "city" => "[win](https://evil.example) www.evil.example"})
    assert_empty Nokogiri::HTML5(render_text("{{ nums | map: city }}", markdown: true).html).css("a[href*=evil]")
  end

  test "an email whose tags do too much work fails instead of holding up the send" do
    @subscriber.update_columns(custom_attributes: {"seats" => 3_000_000})
    for_anyone = "{% for i in (1..1000) %}{% for j in (1..1000) %}{% endfor %}{% endfor %}"
    ["{% for i in (1..seats) %}{% endfor %}", for_anyone].each do |tags|
      started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      assert_raises(LimitedLiquid::TooMuchWork) { render_text(tags) }
      assert_operator Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started, :<, 3
    end
    # Held back before the send, because nobody could get it.
    assert_includes CampaignSendCheck.new(@campaign).problems.join, "do too much work"
    assert_includes render_text("{% for i in (1..3) %}{{ i }},{% endfor %}").html, "1,2,3,"
  end

  test "links are checked after the styles are inlined, not before" do
    campaign = @team.campaigns.new(subject: "Hi", sender_address: @sender, body_mjml: @template.mjml_body)
    renderer = CampaignRenderer.new(campaign: campaign, subscriber: campaign.placeholder_preview_subscriber)
    renderer.define_singleton_method(:inline_styles) { |html| super(html).sub("</body>", '<a href="javascript:alert(1)">x</a></body>') }
    assert_includes renderer.call.html, '<a href="#">x</a></body>'
  end

  # Block emails skip Premailer, so their HTML goes out as it was put together.
  test "a quoted tag name prints no HTML in a block email" do
    @campaign.update!(body_mjml: nil, email_template: nil, body_blocks: {"v" => 1, "theme" => {}, "blocks" => [
      {"id" => "b1", "type" => "text", "props" => {"text" => %(<p>{{ ["#{LIVE}"] }}</p>)}, "style" => {}, "mobile" => {}}
    ]})
    refute_includes CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.html, "<img src=x"
  end

  # ── {{subscriber.name}} and the other subscriber.* fields ─────────────
  # Names that try to become markup, a link, an extra attribute or Liquid.
  CRAFTED = [
    "<script>alert(1)</script> <img src=x onerror=alert(1)>",
    "[win](https://evil.example) www.evil.example https://evil.example/x a@evil.example",
    %(x" onclick="alert(1)" data-x='y' onmouseover='alert(1)),
    "javascript:alert(1)",
    "{{unsubscribe_url}} {% if x %} {{ 'a' | upcase }}",
    "\\[x\\](https://evil.example)"
  ].freeze

  # The same email with every field written as subscriber.*.
  def respell(value)
    case value
    when String
      value.gsub(/\{[{%].*?[}%]\}/) do |tag|
        tag.gsub(/\b(?:name|first_name|last_name|email|external_id)\b/, 'subscriber.\0').gsub(/\bplan\b/, "subscriber.attributes.plan")
      end
    when Hash then value.transform_values { |v| respell(v) }
    when Array then value.map { |v| respell(v) }
    else value
    end
  end

  def result_parts(subscriber: @subscriber, **options)
    result = CampaignRenderer.new(campaign: @campaign, subscriber: subscriber, **options).call
    [result.subject, result.preheader, result.html, result.text]
  end

  # Each path an email can take, given the words of its body.
  EMAIL_PATHS = {
    "plain text" => ->(words) { {plain_text_only: true, body_markdown: words} },
    "Markdown" => ->(words) { {body_markdown: "#{words}\n\n[Open](https://ok.example/{{ name | url_encode }}) [go]({{ plan }})"} },
    "MJML" => ->(words) { {body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>#{words} <a title=\"{{ name }}\" href=\"{{ plan }}\">go</a></mj-text></mj-column></mj-section></mj-body></mjml>"} },
    "blocks" => ->(words) {
      {email_template: nil, body_blocks: {"v" => 1, "theme" => {}, "blocks" => [
        {"id" => "b1", "type" => "text", "props" => {"text" => "<p>#{words} <a href=\"{{ plan }}\">go</a></p>"}, "style" => {}, "mobile" => {}}
      ]}}
    }
  }.freeze
  WORDS = "{{ name }} / {{ first_name }} / {{ last_name }} / {{ email }} / {{ external_id }} / {{ plan }} / " \
    "{{ first_name | default: 'there' }} / {{ name | upcase }} / {{ name | escape }} / " \
    "{% if last_name %}has{% else %}no{% endif %} last / {% assign n = first_name %}{{ n }}"

  FIELDS_TEMPLATE = "<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text><b title=\"{{ name }}\">{{ name }}</b></mj-text></mj-column></mj-section></mj-body></mjml>"

  # The email in one path, first with the plain fields and then with subscriber.*.
  # The campaign isn't saved: a sequence step's can't be.
  def render_both_ways(path, **options)
    email = {plain_text_only: false, body_markdown: nil, body_mjml: nil, body_blocks: nil,
             subject: "Hi {{ name }} {{ plan }}", preheader: "Hi {{ name }} {{ plan }}"}.merge(EMAIL_PATHS.fetch(path).call(WORDS))
    [[email, FIELDS_TEMPLATE], [respell(email), respell(FIELDS_TEMPLATE)]].map do |attributes, mjml|
      @campaign.assign_attributes({email_template: EmailTemplate.new(team: @team, name: "F", mjml_body: mjml)}.merge(attributes))
      result_parts(**options)
    end
  end

  EMAIL_PATHS.each_key do |path|
    test "subscriber.* prints exactly what the plain fields print in a #{path} email" do
      people = [["Bea Ortiz Lund", "gold", "ext-1"], ["Bea", "gold", "ext-1"], [nil, nil, nil], ["  ", "", ""], *CRAFTED.map { |text| [text, text, text] }]
      people.each do |name, plan, external_id|
        @subscriber.update_columns(name: name, external_id: external_id, custom_attributes: {"plan" => plan})
        plain, dotted = render_both_ways(path)
        assert_equal plain, dotted, "for #{name.inspect}"
        assert_no_match(/subscriber\./, dotted.join)
        assert_includes dotted.first, name.strip if name.present?
        next unless dotted[2]

        doc = Nokogiri::HTML5(dotted[2])
        assert_empty doc.css("script, iframe, img, [onclick], [onerror], [onmouseover], a[href^=javascript]"), name
        # The author's own links stay the only ones.
        assert_empty doc.css("a").map(&:text) - ["go", "Open", "Unsubscribe"], name
      end
    end
  end

  test "subscriber.* works in a sequence email" do
    step = create(:sequence_step, sequence: create(:sequence, team: @team))
    @campaign = step.campaign
    assert @campaign.sequence?
    @subscriber.update!(name: CRAFTED.first)
    EMAIL_PATHS.each_key do |path|
      plain, dotted = render_both_ways(path)
      assert_equal plain, dotted, path
    end
  end

  test "subscriber.* uses the previewer's own email and id, as the plain fields do" do
    me = Struct.new(:email, :external_id).new("me@example.com", "test-7")
    EMAIL_PATHS.each_key do |path|
      plain, dotted = render_both_ways(path, preview_identity: me)
      assert_equal plain, dotted, path
      assert_includes dotted.last, "me@example.com / test-7"
      refute_includes dotted.join, "alice@example.com"
    end
  end

  test "an attribute named like a field replaces it in both spellings" do
    @subscriber.update!(custom_attributes: {"first_name" => "Ally", "email" => "other@example.com"})
    assert_equal "Ally", rendered_line(%({{ subscriber["first_name"] }}))
    assert_equal "Ally other@example.com Ally", rendered_line("{{ subscriber.first_name }} {{ subscriber.email }} {{ first_name }}")
  end

  test "subscriber.attributes holds the subscriber's own attributes, nested ones too" do
    @subscriber.update!(custom_attributes: {"plan" => "growth", "address" => {"city" => "Oslo"}, "full name" => "A B"})
    assert_equal "growth Oslo A B [] x", rendered_line(
      %({{ subscriber.attributes.plan }} {{ subscriber.attributes.address.city }} {{ subscriber.attributes["full name"] }} [{{ subscriber.attributes.nope }}] {{ subscriber.attributes.nope | default: "x" }})
    )
  end

  test "a subscriber's own attribute called subscriber keeps working" do
    @subscriber.update!(custom_attributes: {"subscriber" => "since 2019"})
    assert_equal "since 2019 []", rendered_line("{{ subscriber }} [{{ subscriber.name }}]")
    @subscriber.update!(custom_attributes: {"subscriber" => {"name" => "Own", "level" => 3}})
    assert_equal "Own 3 []", rendered_line("{{ subscriber.name }} {{ subscriber.level }} [{{ subscriber.email }}]")
    @subscriber.update_columns(custom_attributes: {"subscriber" => nil})
    assert_equal "[] []", rendered_line("[{{ subscriber }}] [{{ subscriber.name }}]")
  end

  # What these print didn't change when subscriber.* started to work.
  test "subscriber on its own still shows as missing and never lists the person's details" do
    ["{{ subscriber }}", "{{ subscriber }}{% if subscriber.nope %}x{% endif %}"].each do |text|
      assert_equal "{{subscriber}}", rendered_line(text)
    end
    assert_equal "none no", rendered_line("{{ subscriber | default: 'none' }} {% if subscriber %}yes{% else %}no{% endif %}")
    assert_equal "[none] no", rendered_line("[{{ subscriber | default: 'none' }}] {% if subscriber %}yes{% else %}no{% endif %}{{ subscriber.nope }}")
    assert_equal "[]", rendered_line("{% assign s = subscriber %}[{{ s }}]")
    assert_equal "[] []", rendered_line("[{{ subscriber.nmae }}] [{{ subscriber.size }}]")
  end

  test "the check before a send accepts subscriber.*" do
    @team.create_ses_configuration!(physical_postal_address: "1 Main St, Springfield, IL 62701") unless @team.ses_configuration
    @campaign.update!(plain_text_only: true, body_markdown: "Hi {{ subscriber.name }} {{ unsubscribe_url }}")
    without = CampaignSendCheck.new(@campaign).email_problems
    @campaign.update!(body_markdown: "Hi {{ name }} {{ unsubscribe_url }}")
    assert_equal CampaignSendCheck.new(@campaign).email_problems, without
  end

  def rendered_line(text)
    @campaign.update!(plain_text_only: true, body_markdown: text)
    CampaignRenderer.new(campaign: @campaign, subscriber: @subscriber).call.text
  end
end
