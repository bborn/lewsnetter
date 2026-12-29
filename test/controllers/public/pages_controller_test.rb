require "test_helper"

class Public::PagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @original_marketing_url = ENV["MARKETING_BASE_URL"]
    ENV.delete("MARKETING_BASE_URL")
    host! "app.example.test"
    https!
  end

  teardown do
    ENV["MARKETING_BASE_URL"] = @original_marketing_url
  end

  test "pricing shows the price from the billing config and links its canonical URL" do
    get "/pricing"

    assert_response :ok
    assert_select "title", /pricing/i
    assert_select "link[rel=canonical][href=?]", "https://app.example.test/pricing"
    assert_match "$9", response.body
    assert_no_match(/\$(10|19) a month/, response.body)
  end

  test "facts lists every MCP tool" do
    get "/facts"

    assert_response :ok
    Mcp::Tool::Loader.load_all.each { |tool| assert_select "code", text: tool.tool_name }
  end

  test "the app subdomain sends pricing and facts to the marketing host" do
    ENV["MARKETING_BASE_URL"] = "https://example.test"

    %w[/pricing /facts /pricing?utm_source=ads].each do |path|
      get path
      assert_response :moved_permanently
      assert_redirected_to "https://example.test#{path}"
    end
  end

  test "robots.txt points at the sitemap on the marketing host" do
    ENV["MARKETING_BASE_URL"] = "https://example.test/"

    get "/robots.txt"

    assert_response :ok
    assert_equal "text/plain", response.media_type
    assert_match "Sitemap: https://example.test/sitemap.xml", response.body
    assert_match "Disallow: /account/", response.body
  end

  test "every sitemap URL answers" do
    get "/sitemap.xml"

    assert_response :ok
    urls = Nokogiri::XML(response.body).css("loc").map(&:text)
    assert_includes urls, "https://app.example.test/pricing"
    urls.each do |url|
      get URI.parse(url).path
      assert_response :ok, "#{url} did not answer"
    end
  end

  test "llms.txt links the pages on this host" do
    get "/llms.txt"

    assert_response :ok
    assert_equal "text/plain", response.media_type
    assert_match "https://app.example.test/facts", response.body
  end

  test "SOURCE_REPO_URL replaces the upstream repo link on the public pages" do
    original = ENV["SOURCE_REPO_URL"]
    ENV["SOURCE_REPO_URL"] = "https://git.example.test/fork"

    %w[/ /facts /privacy].each do |path|
      get path
      assert_response :ok
      assert_match "https://git.example.test/fork", response.body, path
      assert_no_match %r{github\.com/bborn/lewsnetter}, response.body, path
    end
  ensure
    ENV["SOURCE_REPO_URL"] = original
  end

  test "sign-in has a real title and description" do
    get "/users/sign_in"

    assert_select "title", /Sign in/
    assert_select "meta[name=description][content=?]", I18n.t("application.description")
    assert_no_match(/You can update this description/, response.body)
  end
end
