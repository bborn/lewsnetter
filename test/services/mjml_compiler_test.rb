require "test_helper"

class MjmlCompilerTest < ActiveSupport::TestCase
  ROW = %(<mj-section><mj-column><mj-text>Hi {{ first_name | default: "you" }} &amp; friends</mj-text><mj-button href="{{url}}">Go</mj-button></mj-column></mj-section>)

  def page(body, head = "") = "<mjml><mj-head>#{head}</mj-head><mj-body>#{body}</mj-body></mjml>"

  # Pages, and MJML the compiler refuses.
  TEMPLATES = {
    "sample campaign" => -> { Teams::SampleTemplate::MJML },
    "variables" => -> { page(%(<mj-raw>{% if vip %}</mj-raw>#{ROW}<mj-raw>{% endif %}</mj-raw><mj-section background-url="{{bg}}"><mj-column><mj-text>{{{raw}}}</mj-text></mj-column></mj-section>)) },
    "non-ASCII" => -> { page("<mj-section><mj-column><mj-text>Zażółć 日本語 👩‍👩‍👧 \u2028 \u2029 \u00a0 &#xD800; ‏عربي</mj-text></mj-column></mj-section>", "<mj-title>Ünï</mj-title>") },
    "large" => -> { page(ROW * 300) },
    "head and every kind of block" => -> {
      page(<<~BODY, <<~HEAD)
        <mj-hero background-color="#fff"><mj-text>Hero</mj-text></mj-hero>
        <mj-wrapper><mj-section css-class="x"><mj-group><mj-column mj-class="big"><mj-text>a</mj-text></mj-column><mj-column><mj-image src="https://example.com/a.png" /></mj-column></mj-group></mj-section></mj-wrapper>
        <mj-section><mj-column><mj-divider /><mj-spacer height="9px" /><mj-table><tr><td>1</td></tr></mj-table><mj-raw><!-- raw --><b>x</b></mj-raw>
        <mj-social><mj-social-element name="facebook" href="https://example.com">F</mj-social-element></mj-social>
        <mj-navbar hamburger="hamburger"><mj-navbar-link href="/a">A</mj-navbar-link></mj-navbar>
        <mj-accordion><mj-accordion-element><mj-accordion-title>T</mj-accordion-title><mj-accordion-text>B</mj-accordion-text></mj-accordion-element></mj-accordion>
        <mj-carousel><mj-carousel-image src="https://example.com/1.png" /><mj-carousel-image src="https://example.com/2.png" /></mj-carousel></mj-column></mj-section>
      BODY
        <mj-font name="Lato" href="https://example.com/lato.css" /><mj-breakpoint width="400px" /><mj-preview>Peek</mj-preview>
        <mj-attributes><mj-all font-family="Lato" /><mj-class name="big" padding="30px" /></mj-attributes>
        <mj-style>.x{color:{{color}}}</mj-style><mj-style inline="inline">.x td{color:red}</mj-style>
        <mj-html-attributes><mj-selector path=".x"><mj-html-attribute name="data-id">7</mj-html-attribute></mj-selector></mj-html-attributes>
      HEAD
    },
    "stray bytes" => -> { page("<mj-section><mj-column><mj-text>a\xFFb \xE2\x82 c</mj-text></mj-column></mj-section>") },
    "include" => -> { page(%(<mj-include path="./secret.mjml" />#{ROW})) },
    "unknown tag" => -> { page("<mj-nope />") },
    "unfilled colour" => -> { page(%(<mj-section background-color="{{color}}"></mj-section>)) },
    "bad attribute" => -> { page(%(<mj-section colour="red"></mj-section>)) },
    "unclosed tag" => -> { "<mjml><mj-body><mj-section>" },
    "not MJML" => -> { "just words" },
    "nothing" => -> { "" }
  }.freeze
  REFUSED = ["unknown tag", "unfilled colour", "bad attribute", "not MJML", "nothing"].freeze

  # Carousels and menus get random ids.
  def without_random_ids(html) = html.gsub(/(?<!\h)\h{16}(?!\h)/, "ID")

  test "gives the same HTML as the mjml command, whatever was compiled before" do
    inputs = TEMPLATES.transform_values { |build| instance_exec(&build) }
    Mjml.valid_mjml_binary
    expected = inputs.each_slice(4).flat_map do |slice|
      slice.map { |name, mjml| Thread.new { [name, Mjml::Parser.new(nil, mjml).render] } }.map(&:value)
    end.to_h

    2.times do
      inputs.each do |name, mjml|
        assert_equal without_random_ids(expected[name]), without_random_ids(MjmlCompiler.compile(mjml)), name
      end
    end
    assert_equal REFUSED, expected.select { |_, html| html.empty? }.keys
  end

  test "bad MJML raises only when Mjml is told to raise, and keeps the process" do
    pid = -> { EmailBlocks::Worker.instance.instance_variable_get(:@process).pid }
    assert_equal "", MjmlCompiler.compile(page("<mj-nope />"))
    before = pid.call
    original, Mjml.raise_render_exception = Mjml.raise_render_exception, true
    error = assert_raises(Mjml::Parser::ParseError) { MjmlCompiler.compile(page("<mj-nope />")) }
    assert_match "mj-nope", error.message
    assert_equal before, pid.call
  ensure
    Mjml.raise_render_exception = original
  end

  test "refuses MJML that is too large, or that makes a page that is" do
    image = %(<mj-section><mj-column><mj-image src="data:image/png;base64,#{"A" * 700_000}" /></mj-column></mj-section>)
    assert_includes MjmlCompiler.compile(page(image)), "AAAA"
    error = assert_raises(MjmlCompiler::TooLarge) { MjmlCompiler.compile(page(image * 2)) }
    assert_equal "This email's MJML is 1.4 MB, and the limit is 1 MB. #{MjmlCompiler::SMALLER}", error.message
    error = assert_raises(MjmlCompiler::TooLarge) { MjmlCompiler.compile(page("<mj-raw>#{"<div>" * 5_000}</mj-raw>")) }
    assert_match(/comes out as a page of \d+ MB/, error.message)
  end

  # Node says "Invalid string length" then, not a size.
  test "a page longer than JavaScript allows is too large, not bad MJML" do
    script = File.read(EmailBlocks::Worker::SCRIPT).sub("const out = await render(mjml, options)", 'const out = {html: "x".repeat(2 ** 30), errors: []}')
    Tempfile.create(["worker", ".mjs"], File.dirname(EmailBlocks::Worker::SCRIPT)) do |file|
      file.write(script)
      file.flush
      real = EmailBlocks::Worker.instance
      broken = EmailBlocks::Worker.new(command: ["node", file.path, real.send(:mjml_package)])
      EmailBlocks::Worker.instance_variable_set(:@instance, broken)
      error = assert_raises(MjmlCompiler::TooLarge) { MjmlCompiler.compile(page(ROW)) }
      assert_match "over 500 MB", error.message
    ensure
      EmailBlocks::Worker.instance_variable_set(:@instance, real)
      broken&.stop
    end
  end

  test "never reads files, even when asked" do
    Tempfile.create(["secret", ".mjml"], Rails.root.join("tmp")) do |file|
      file.write("<mj-section><mj-column><mj-text>SECRET</mj-text></mj-column></mj-section>")
      file.flush
      request = {action: "mjml", mjml: page(%(<mj-include path="./#{File.basename(file.path)}" />)), options: {ignoreIncludes: false, filePath: Rails.root.join("tmp").to_s}}
      refute_includes EmailBlocks::Worker.instance.call(request).fetch("html"), "SECRET"
    end
  end

  # An empty page would hide the reason, so this raises whatever Mjml is told.
  test "a missing compiler raises instead of giving an empty page" do
    ENV["NODE_BIN"], node = "no-such-node", ENV["NODE_BIN"]
    working = EmailBlocks::Worker.instance
    EmailBlocks::Worker.instance_variable_set(:@instance, EmailBlocks::Worker.new)
    error = assert_raises(EmailBlocks::Worker::Unavailable) { MjmlCompiler.compile(page(ROW)) }
    assert_match "no-such-node", error.message
  ensure
    EmailBlocks::Worker.instance_variable_set(:@instance, working)
    ENV["NODE_BIN"] = node
  end
end
