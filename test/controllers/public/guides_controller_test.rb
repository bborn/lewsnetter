require "test_helper"

class Public::GuidesControllerTest < ActionDispatch::IntegrationTest
  PATHS = %w[/guides /guides/send-newsletter-from-claude /data/newsletter-sending-cost].freeze

  setup do
    @original_env = ENV.to_h.slice("MARKETING_BASE_URL", "APP_BASE_URL")
    ENV["MARKETING_BASE_URL"] = "https://example.test"
    ENV["APP_BASE_URL"] = "https://app.example.test"
    host! "example.test"
    https!
  end

  teardown do
    %w[MARKETING_BASE_URL APP_BASE_URL].each { |key| ENV[key] = @original_env[key] }
  end

  test "each page answers with its own title, description and canonical URL" do
    titles = PATHS.map do |path|
      get path
      assert_response :ok, path
      assert_select "link[rel=canonical][href=?]", "https://example.test#{path}"
      assert_select "meta[name=description]:not([content=?])", I18n.t("application.description")
      assert_no_match "—", css_select("article").text, "#{path} has an em dash"
      css_select("title").text
    end
    assert_equal titles.uniq, titles
  end

  test "installs without a marketing site neither serve nor link the pages" do
    ENV.delete("MARKETING_BASE_URL")

    PATHS.each do |path|
      get path
      assert_response :not_found, path
    end
    %w[/ /sitemap.xml /llms.txt].each do |path|
      get path
      assert_response :ok
      assert_no_match %r{/guides|/data/newsletter}, response.body, path
    end
  end

  test "the app subdomain sends the pages to the marketing host" do
    host! "app.example.test"

    PATHS.each do |path|
      get path
      assert_response :moved_permanently
      assert_redirected_to "https://example.test#{path}"
    end
  end

  test "the footer, sitemap and llms.txt link the pages" do
    get "/pricing"
    assert_select "footer a[href='/guides']"

    get "/sitemap.xml"
    urls = Nokogiri::XML(response.body).css("loc").map(&:text)
    PATHS.each { |path| assert_includes urls, "https://example.test#{path}" }

    get "/llms.txt"
    (PATHS - ["/guides"]).each { |path| assert_match "https://example.test#{path}", response.body }

    get "/guides"
    (PATHS - ["/guides"]).each { |path| assert_select "article a[href=?]", path }
  end

  test "the cost table adds Amazon's charge to our own price" do
    get "/data/newsletter-sending-cost"

    row = css_select("tbody tr").find { |tr| tr.text.include?("hosted, your own SES") }
    assert_equal %w[$10.40 $12 $14 $20 $30], row.css("td").drop(1).map(&:text)
  end

  test "every cost row has a price or a gap for every list size" do
    NewsletterCostComparison::VENDORS.each do |row|
      assert_equal NewsletterCostComparison::LIST_SIZES.size, row.prices.size, row.name
    end
  end

  test "the Claude guide shows this install's MCP address and only tools that exist" do
    get "/guides/send-newsletter-from-claude"

    assert_match "claude mcp add --transport http lewsnetter https://app.example.test/mcp/messages", response.body
    named = response.body.scan(/campaigns_[a-z_]+/).uniq
    assert_equal 3, named.size
    assert_empty named - Mcp::Tool::Loader.load_all.map(&:tool_name)
  end
end
