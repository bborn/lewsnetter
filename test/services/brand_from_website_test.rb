require "test_helper"

class BrandFromWebsiteTest < ActiveSupport::TestCase
  # Serves these instead of the web. An unknown address is unreachable.
  class Shelf
    attr_reader :asked

    def initialize(pages) = (@pages, @asked = pages, [])

    def get(address, types:, max_bytes:)
      @asked << address
      type, body = @pages[address]
      raise PublicFetch::Unreachable unless type && types.any? { |t| type.start_with?(t) } && body.bytesize <= max_bytes
      PublicFetch::Reply.new(url: address, type: type, body: body)
    end
  end

  def site(html = file_fixture("websites/northlight.html").read, **more)
    @shelf = Shelf.new({"https://a.example" => ["text/html", html], "https://a.example/site.css" => ["text/css", file_fixture("websites/northlight.css").read],
                        "https://a.example/logo.png" => ["image/png", "png bytes"], "https://a.example/icon.png" => ["image/png", "icon bytes"]}.merge(more.transform_keys(&:to_s)))
    BrandFromWebsite.new("https://a.example", fetch: @shelf).call
  end

  def page(body = "", css: "", head: "") = "<html><head>#{head}<style>#{css}</style></head><body>#{body}</body></html>"

  test "finds the name, colors, fonts, button shape and logos" do
    found = site

    assert_equal "Northlight Pottery", found["name"]
    assert_equal({"primary" => "#1d4ed8", "accent" => "#ea580c", "ink" => "#1c1917"}, found["colors"])
    assert_equal({"body" => "Helvetica", "heading" => "Georgia"}, found["fonts"])
    assert_equal({"body" => "Inter", "heading" => "Playfair Display"}, found["site_fonts"])
    assert_equal 8, found["radius"]
    drawn, *files = found["logos"]
    svg = Base64.decode64(drawn.delete_prefix("data:image/svg+xml;base64,"))
    assert_match(/\A<svg .*xmlns="http:\/\/www\.w3\.org\/2000\/svg"/, svg)
    assert_match(/color="#1c1917"/, svg)
    assert_empty Nokogiri::XML(svg).errors
    assert_equal ["png bytes", "icon bytes"], files.map { |file| Base64.decode64(file.delete_prefix("data:image/png;base64,")) }
  end

  test "what it finds makes a brand kit that can be saved" do
    team = FactoryBot.create(:onboarded_user).current_team
    found = site
    assert BrandKit.new(team: team, name: found["name"], look: {"colors" => found["colors"], "fonts" => found["fonts"], "button" => {"radius" => found["radius"]}}).valid?
  end

  test "reads every way of writing a color, and nothing else" do
    {"#1d4ed8" => "#1d4ed8", "#ABC" => "#aabbcc", "#1d4ed8ff" => "#1d4ed8", "rgb(29, 78, 216)" => "#1d4ed8", "rgb(29 78 216 / 1)" => "#1d4ed8", "hsl(0, 100%, 50%)" => "#ff0000", "hsl(120 100% 25%)" => "#008000",
     "oklch(62.8% 0.2577 29.23)" => "#ff0000", "#1d4ed810" => nil, "rgba(0,0,0,.1)" => nil, "red;}" => nil, "url(x)" => nil, "rgb(1)" => nil, "" => nil, "currentcolor" => nil}.each do |css, hex|
      if hex.nil?
        assert_nil BrandFromWebsite::Color.parse(css)&.hex, css
      else
        assert_equal hex, BrandFromWebsite::Color.parse(css)&.hex, css
      end
    end
  end

  test "a page with nothing to go on gives nothing" do
    ["", "just words", page, page(css: "body{margin:0}"), "<html>" * 3].each { |html| assert_nil site(html), html }
    assert_raises(PublicFetch::Unreachable) { site("x", "https://a.example": nil) }
  end

  test "a style sheet or logo that can't be read is left out" do
    found = site("https://a.example/site.css": nil, "https://a.example/logo.png": ["text/html", "no"], "https://a.example/icon.png": ["image/x-evil", "no"])
    assert_equal "#1d4ed8", found["colors"]["primary"]
    assert_equal 1, found["logos"].size
  end

  test "the team's own logo comes before partners' logos and photos in a brand folder" do
    pictures = %w[mark.png nike.png puma.png uploads/brand/team-photo.jpg].to_h { |path| ["https://a.example/#{path}", ["image/png", path]] }
    [
      "<header><a href=/><img src=mark.png></a></header><section class=brands><img src=nike.png><img src=puma.png></section>",
      "<header><img src=mark.png></header><img src=/uploads/brand/team-photo.jpg>",
      "<div class=logo><div><div><div><div><picture><img src=mark.png></picture></div></div></div></div></div>"
    ].each do |html|
      first = site(html, **pictures)&.dig("logos", 0)
      assert_equal "data:image/png;base64,#{Base64.strict_encode64("mark.png")}", first, html
    end
  end

  test "whatever the page says, only plain values come out" do
    nasty = '"><script>alert(1)</script>{{ email }}'
    found = site(page(%(<img class="logo" src="javascript:alert(1)"><img class="logo" src="file:///etc/passwd"><svg class="logo" onload="alert(1)"><use href="#x"/></svg><a class="btn" style="background:#1d4ed8;border-radius:99999999px;font-family:#{CGI.escapeHTML(nasty)}">x</a>),
      css: "body{font-family:'#{nasty.delete("<>")}'}h1{font-family:{{x}}}", head: %(<title>#{CGI.escapeHTML(nasty)}</title><script type="application/ld+json">[1,{"@type":["Store"],"name":{"x":1},"logo":[null]},{"@graph":"x"}]</script>)))

    assert_equal({"primary" => "#1d4ed8", "accent" => found["colors"]["accent"]}, found["colors"])
    assert_match(/\A#\h{6}\z/, found["colors"]["accent"])
    assert_equal 40, found["radius"]
    assert_nil found["logos"]
    assert_nil found["site_fonts"]
    assert_equal nasty, found["name"] # text, which every place that shows it escapes
    assert_empty @shelf.asked.grep(/\A(?!https?:|javascript:|file:)/)
  end

  test "pages built to be slow are not" do
    n = 200_000
    ["/*" * n, "{" * n, "}" * n, "a{" * n, ":root{--a:" + "var(--a) " * 40 + "}a{color:var(--a)}", "a" * n, ".a" * n + "{color:red}", "a{color:" + "var(" * n + "}", "a{" + ";" * n + "}", ":root{" + "--a:b;" * n + "}",
      "a{color:rgb(" + " " * n + "}", "," * n + "{color:#1d4ed8}"].each do |css|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      site(page("<h1>x</h1>", css: css))
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2, css.first(20)
    end
    ["<div>" * n, "<a class=logo>" * 5000, "<p #{(1..5000).map { |i| "a#{i}=1" }.join(" ")}>", "<title>#{" | " * n}</title>",
      # The XML library can't be stopped while it searches, so these would hold up every job.
      "<header>" * 380 + "<img>" * 22_000, "<nav class=logo>" * 380 + "<svg></svg>" * 100_000, "<p class=a id=b>" + "<b class=a id=b></b>" * 100_000,
      "<meta property=og:site_name name=application-name>" * 50_000, "<a style=c></a><h1 style=c></h1>" * 60_000].each do |html|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      site(html)
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2, html.first(20)
    end
  end
end
