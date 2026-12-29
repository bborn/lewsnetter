require "test_helper"
require "support/signup_forms"

# The code an owner pastes into their own site.
class SignupEmbedTest < ActionDispatch::IntegrationTest
  include SignupForms

  QUESTIONS = [
    {key: "city", label: "City", required: true},
    {key: "story", label: "Your \"story\" <b>", kind: "long_text"},
    {key: "size", label: "Size", kind: "choose_one", choices: ["S", "M & L"], required: true},
    {key: "colour", label: "Colour", kind: "choose_one", choices: %w[a b c d e f]},
    {key: "topics", label: "Topics {{ x }}", kind: "choose_several", choices: ["Roses", "Herbs, fresh"], required: true},
    {key: "calls", label: "You may call me", kind: "checkbox"}
  ].freeze

  def embed(style = "card", form = @form.reload) = Signups::Embed.new(form, style).html

  def fields(html = embed) = Nokogiri::HTML5.fragment(html)

  # Sent from a page on the owner's site, by a browser that has seen nothing of ours.
  def send_embed(html = embed, email: "new@list.example", **more)
    @visitor = @visitor.to_i + 1
    note = fields(html).at_css("[name=embed]")["value"]
    post path, params: {embed: note, notes_2: "", email: email, **more},
      headers: {"REMOTE_ADDR" => "203.0.113.#{@visitor}", "Origin" => "https://blog.example", "Sec-Fetch-Site" => "cross-site"}
  end

  test "a sign-up from another site, at once and without a stamp" do
    send_embed
    assert_redirected_to "#{path}/sent"
    assert_equal ["blog.example", @form.wording], last_signup.values_at(:source_host, :wording)
    assert_equal 1, @emails.size
  end

  test "code from before a change still works, and the words that were read are kept" do
    old = embed
    words = @form.wording
    @form.update!(headline: "Something else", consent_line: "Other words.")
    send_embed(old)
    assert_response :see_other
    assert_equal words, last_signup.wording

    # A question it doesn't have must be answered first, on our page.
    @form.update!(extra_fields: QUESTIONS.first(1))
    send_embed(old, email: "two@list.example")
    assert_response :unprocessable_content
    assert_select "[id='fields.city-problem']", "Fill this in."
    assert_select "input[name=email][value='two@list.example']"
    assert_select "input[name=embed]", 0
    stamp = css_select("input[name=stamp]").first["value"]
    travel 5.seconds
    post path, params: {stamp: stamp, email: "two@list.example", fields: {city: "Duluth"}}
    assert_response :see_other
    assert_equal "Something else", last_signup.wording["headline"], "now they have read our page"
  end

  test "somebody who puts a missed answer right at once isn't asked to press again" do
    @form.update!(extra_fields: QUESTIONS.first(1))
    freeze_time
    send_embed
    assert_response :unprocessable_content
    stamp = css_select("[name=stamp]").first["value"]
    post path, params: {stamp: stamp, notes_2: "", email: "new@list.example", fields: {city: "Duluth"}}
    assert_redirected_to "#{path}/sent"

    # Without a good note the page is as new as any other.
    post path, params: {embed: "made-up", notes_2: "", email: "two@list.example"}
    post path, params: {stamp: css_select("[name=stamp]").first["value"], notes_2: "", email: "two@list.example", fields: {city: "Duluth"}}
    assert_response :unprocessable_content
  end

  test "a made-up note, or another form's, is no note" do
    other = signup_form(name: "Other")
    [nil, "x", embed.reverse, fields(embed("card", other)).at_css("[name=embed]")["value"]].each do |note|
      post path, params: {embed: note, email: "new@list.example"}
      assert_response :unprocessable_content
    end
    post path, params: {embed: {a: "b"}, email: "new@list.example"}
    assert_response :unprocessable_content
    assert_equal 0, Signup.count
  end

  test "the same answer for every address, and the trap works" do
    @team.subscribers.create!(email: "on@list.example", subscribed: true)
    @team.suppressions.create!(email: "blocked@list.example", reason: "complaint", suppressed_at: 1.day.ago)
    html = embed
    answers = %w[new on blocked].map do |name|
      send_embed(html, email: "#{name}@list.example")
      [response.status, response.body, response.headers.except("x-request-id", "x-runtime")]
    end
    assert_equal 1, answers.uniq.size
    assert_no_difference(-> { Signup.count }) { send_embed(html, notes_2: "spam") }
    assert_response :see_other
  end

  test "it has the same fields as the page, in both styles" do
    @form.update!(extra_fields: QUESTIONS, first_name_required: true, intro: "One\nline.\n\nTwo.")
    get path
    seen = ->(nodes) { nodes.css("input, select, textarea").map { |f| [f["name"], f["type"], f["value"], f.key?("required"), f["maxlength"]] }.reject { it[0].in?(%w[stamp embed notes_2]) } }
    page = seen.call(Nokogiri::HTML5(response.body))
    Signups::Embed::STYLES.each do |style|
      html = embed(style)
      assert_equal page, seen.call(fields(html)), style
      form = fields(html).at_css("form")
      assert_equal [@form.url, "post", "_blank", "utf-8"], %w[action method target accept-charset].map { form[it] }
      assert_equal ["a", "b", "c", "d", "e", "f"], form.css("option").pluck("value").drop(1)
      assert_equal "Topics {{ x }} (optional)".sub(" (optional)", ""), form.css("legend").last.text
      assert_includes form.text, "Your \"story\" <b>"
      assert_includes form.text, @form.consent_line
    end
  end

  test "nothing in it that site builders take out, read or load" do
    @form.update!(extra_fields: QUESTIONS, intro: "One\nline.\n\nTwo.")
    Signups::Embed::STYLES.each do |style|
      html = embed(style)
      tree = fields(html)
      assert_empty tree.css("script, style, link, iframe, [id], [class]"), style
      assert_equal ["#{@form.url}/seen.gif"], tree.css("[src], [srcset], [background]").map { it["src"] }
      assert_empty tree.css("*").flat_map(&:keys).grep(/\Aon/)
      assert_no_match(/[{}]|\n\s*\n|<!--/, html)
      assert_equal 1, tree.children.reject { it.text.blank? }.size
      # A label and its box on one line, or an old WordPress editor parts them.
      tree.css("label").each { assert_no_match(/\n/, it.to_html) }
      # Shown only to robots, also where a site's own style is lost.
      assert_match(/left:-9999px/, tree.at_css("[aria-hidden]")["style"])
    end
    assert_empty fields(embed("plain")).css("[style*=color], [style*=font-family]")
  end

  test "the card has the brand kit's look, also with quotes in a font's name" do
    @team.create_brand_kit!(look: {"colors" => {"primary" => "#2f5d46"}, "fonts" => {"body" => "Courier New"}})
    card = fields
    assert_includes card.at_css("button")["style"], "background:#2f5d46"
    assert_includes card.at_css("form")["style"], "'Courier New', Courier, monospace"
  end

  test "a long form fits in Webflow's 50,000 characters" do
    questions = Array.new(10) { |n| {key: "k#{n}", label: "A question of the usual length, number #{n}?", kind: "choose_several", choices: Array.new(12) { "Choice number #{it}" }} }
    @form.update!(extra_fields: questions)
    assert_operator embed.size, :<, 50_000
  end
end
