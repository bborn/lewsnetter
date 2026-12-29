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

  setup { forget }
  teardown do
    forget
    StylesheetDownloads.answer = nil
  end

  def forget = EmailInliner.instance_variable_get(:@kept).clear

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
    real = EmailInliner.method(:now).unbind
    EmailInliner.define_singleton_method(:now) { clock }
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
  ensure
    EmailInliner.define_singleton_method(:now, real.bind(EmailInliner))
  end

  test "a server that hangs costs one timeout, however many stylesheets it has" do
    with_constant(:TIMEOUT, 0.3) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      urls = downloads(->(_) { sleep 30 }) { 3.times { |i| assert_includes inline(page(FONT, "#{FONT}&#{i}")), "Hi" } }
      assert_equal [FONT], urls
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    end
    assert_equal 1, downloads { assert_includes inline(page("https://other.example.com/a.css")), "@font-face" }.size
  end

  test "drops the oldest stylesheets when they take too much room" do
    with_constant(:MAX_BYTES, 5_000) do
      downloads { 4.times { |i| inline(page("#{FONT}&#{i}")) } }
      assert_empty downloads { inline(page("#{FONT}&3")) }
      assert_equal 1, downloads { inline(page("#{FONT}&0")) }.size
    end
  end

  test "still refuses internal addresses" do
    server = TCPServer.new("127.0.0.1", 0)
    StylesheetDownloads.answer = ->(url) { SsrfFilter.method(:get).super_method.call(url) }
    assert_includes inline(page("http://127.0.0.1:#{server.addr[1]}/a.css")), "Hi"
    assert_nil server.wait_readable(0.1), "it connected"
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
