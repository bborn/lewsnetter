require "test_helper"

class EmailInlinerTest < ActiveSupport::TestCase
  FONT = "https://fonts.example.com/css?family=Ubuntu:300,400"
  CSS = <<~CSS
    /* latin */
    @font-face { font-family: 'Ubuntu'; src: url(https://fonts.example.com/u.ttf) format('truetype'); }
    td { color: #123456 }
    @media only screen { .m { width: 100% !important } }
  CSS
  Answer = Struct.new(:code, :body)

  setup do
    @kept = EmailInliner.stylesheets
    forget
  end

  teardown do
    EmailInliner.stylesheets = @kept
    StylesheetDownloads.answer = nil
  end

  def forget(**options) = EmailInliner.stylesheets = EmailInliner::Stylesheets.new(**options)

  def kept = EmailInliner.stylesheets.instance_variable_get(:@kept)

  # What was downloaded while the block ran.
  def downloads(answer = ->(_) { Answer.new("200", CSS.dup) })
    urls = []
    StylesheetDownloads.answer = lambda do |url|
      urls << url
      answer.call(url)
    end
    yield
    urls
  end

  # As MJML writes a web font: once as a link and once as an import.
  def page(*fonts)
    links = fonts.map { |f| %(<link href="#{f}" rel="stylesheet" type="text/css"><style type="text/css">@import url(#{f});</style>) }
    "<html><head>#{links.join}</head><body><table><tr><td class=\"m\">Hi é</td></tr></table></body></html>"
  end

  def inline(html, by = EmailInliner)
    by.new(html, with_html_string: true, warn_level: Premailer::Warnings::SAFE).to_inline_css
  end

  test "a campaign downloads its fonts once, whoever it is for" do
    campaign = create(:team).campaigns.new(subject: "Hi", body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>Hi {{name}}</mj-text></mj-column></mj-section></mj-body></mjml>")
    people = %w[Ana Ben].map { |name| campaign.placeholder_preview_subscriber.tap { |person| person.name = name } }
    urls = downloads { people.each { |person| assert_includes CampaignRenderer.new(campaign: campaign, subscriber: person).call.html, person.name } }
    assert_equal 1, urls.size
  end

  test "two emails cause one download, and are what Premailer alone would make" do
    real = MjmlCompiler.compile("<mjml><mj-body><mj-section><mj-column><mj-text>Hi</mj-text></mj-column></mj-section></mj-body></mjml>")
    assert_includes real, "fonts.googleapis.com", "MJML no longer links its default font"
    # The second link to the same stylesheet doesn't count, so this cell stays red.
    red = page(FONT, FONT).sub("<style", "<style>td { color: red }</style><style")
    [page(FONT), page(FONT, "#{FONT}&b"), red, real].each do |html|
      expected = nil
      downloads { expected = inline(html, Premailer) }
      assert_includes expected, "@font-face"
      urls = downloads { 2.times { assert_equal expected, inline(html) } }
      assert_equal urls.uniq, urls
      assert_not_empty urls
      forget
    end
  end

  test "a stylesheet's own imports are kept too" do
    answer = ->(url) { Answer.new("200", url.end_with?("inner") ? CSS.dup : "@import url(#{FONT}&inner);") }
    expected = nil
    downloads(answer) { expected = inline(page(FONT), Premailer) }
    assert_includes expected, "#123456"
    assert_equal 2, downloads(answer) { 2.times { assert_equal expected, inline(page(FONT)) } }.size
  end

  test "a kept stylesheet is downloaded again after an hour, a failed one after a minute" do
    clock = 1000.0
    forget(clock: -> { clock })
    assert_equal 1, downloads { inline(page(FONT)) }.size
    clock += 3599
    assert_empty downloads { inline(page(FONT)) }
    clock += 2
    failed = ->(_) { Answer.new("503", "") }
    bare = nil
    assert_equal 1, downloads(failed) { bare = inline(page(FONT)) }.size
    assert_equal inline(page, Premailer), bare
    clock += 59
    assert_empty downloads { assert_equal bare, inline(page(FONT)) }
    clock += 2
    assert_equal 1, downloads { assert_includes inline(page(FONT)), "@font-face" }.size
  end

  test "a stylesheet that hangs costs one timeout, and the others on its server still work" do
    with_constant(:TIMEOUT, 0.3) do
      hang = ->(url) { url.end_with?("slow") ? sleep(30) : Answer.new("200", CSS.dup) }
      urls = downloads(hang) { 3.times { assert_includes inline(page("#{FONT}&slow", FONT)), "@font-face" } }
      assert_equal ["#{FONT}&slow", FONT], urls
    end
  end

  test "one email gets so many stylesheets and so many seconds, and what it cut short isn't held against anyone" do
    many = Array.new(30) { |i| "#{FONT}&#{i}" }
    2.times { |i| assert_equal (i == 0) ? 20 : 0, downloads { inline(page(*many)) }.size }
    forget
    with_constant(:MAX_SECONDS, 0.5) do
      with_constant(:TIMEOUT, 0.4) do
        slow = ->(_) { sleep(0.35) || Answer.new("200", CSS.dup) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        assert_equal 2, downloads(slow) { inline(page(*many.first(5))) }.size
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
      end
    end
    assert_equal [many.first], kept.keys.map(&:first)
  end

  test "keeps so many bytes and so many stylesheets, and drops the least used first" do
    forget(max_bytes: 5 * (FONT.bytesize + CSS.bytesize))
    downloads { 4.times { |i| inline(page("#{FONT}&#{i}")) } }
    downloads { inline(page("#{FONT}&0")) }
    downloads { inline(page("#{FONT}&4")) }
    assert_empty downloads { inline(page("#{FONT}&0")) }
    assert_equal 1, downloads { inline(page("#{FONT}&1")) }.size

    forget
    400.times { |i| EmailInliner.stylesheets.keep([i.to_s, nil], nil) }
    assert_equal [300, ["399", nil]], [kept.size, kept.keys.last]
    assert_equal kept.sum { |_, entry| entry[:size] }, EmailInliner.stylesheets.instance_variable_get(:@bytes)
  end

  test "a very large stylesheet is used for its email but not kept" do
    large = ->(_) { Answer.new("200", CSS + "/*#{"x" * 600_000}*/") }
    assert_equal 2, downloads(large) { 2.times { assert_includes inline(page(FONT)), "@font-face" } }.size
    assert_empty kept
  end

  test "still refuses internal addresses" do
    server = TCPServer.new("127.0.0.1", 0)
    StylesheetDownloads.answer = ->(url) { SsrfFilter.method(:get).super_method.call(url) }
    assert_includes inline(page("http://127.0.0.1:#{server.addr[1]}/a.css")), "Hi"
    assert_nil server.wait_readable(0.1), "it connected"
    assert_empty kept
  ensure
    server.close
  end

  def with_constant(name, value)
    original = EmailInliner.const_get(name)
    EmailInliner.send(:remove_const, name)
    EmailInliner.const_set(name, value)
    yield
  ensure
    EmailInliner.send(:remove_const, name)
    EmailInliner.const_set(name, original)
  end
end
