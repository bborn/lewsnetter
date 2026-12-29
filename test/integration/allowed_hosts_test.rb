# frozen_string_literal: true

require "test_helper"
require "open3"

class AllowedHostsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  KEYS = ["ALLOWED_HOSTS", *AllowedHosts::ADDRESS_SETTINGS].freeze
  SETTINGS = {
    "ALLOWED_HOSTS" => "alias.acme.example, Second.acme.example",
    "BASE_URL" => "https://post.acme.example",
    "APP_BASE_URL" => nil,
    "MARKETING_BASE_URL" => "https://www.acme.example/"
  }.freeze
  BASE = "https://post.acme.example"
  TEAM_HOST = "email.brand.example"

  # The app behind the same middleware a boot with ALLOWED_HOSTS puts there.
  # The last test boots for real, to check it does.
  Protected = Class.new do
    def call(env)
      return Rails.application.call(env) unless AllowedHosts.on?

      config = Struct.new(:hosts, :host_authorization, :middleware).new(nil, nil, Middleware.new)
      AllowedHosts.protect(config)
      ActionDispatch::HostAuthorization.new(AllowedHosts::UseConfiguredAddress.new(Rails.application),
        config.hosts, **config.host_authorization).call(env)
    end
  end
  Middleware = Class.new do
    def insert_after(...) = nil
    def move_before(...) = nil
  end

  setup do
    @original = ENV.to_h.slice(*KEYS)
    set(SETTINGS)
    @team = create(:team)
    @team.create_ses_configuration!(region: "us-east-1", unsubscribe_host: "Email.Brand.example")
    @subscriber = @team.subscribers.create!(email: "u@example.com", external_id: "u-1", subscribed: true)
    @unsubscribe = "/unsubscribe/#{@subscriber.to_sgid(for: "unsubscribe")}"
  end

  teardown { KEYS.each { |key| ENV[key] = @original[key] } }

  def app = @app ||= Protected.new

  test "off, any host is answered and metadata follows the request, as before" do
    [nil, "", "  "].each do |unset|
      set("ALLOWED_HOSTS" => unset)
      assert_equal "https://anything.example", metadata("anything.example")
      assert_equal "https://forwarded.example:8443", metadata("anything.example", "X-Forwarded-Host" => "forwarded.example:8443")
      ask :post, "/mcp/messages", "anything.example"
      assert_includes response.headers["www-authenticate"], '"https://anything.example/.well-known'
      ask :get, "/track/c/broken", "anything.example"
      assert_equal "https://anything.example/", response.location
    end
  end

  test "the configured hosts are answered, in any case and on any port" do
    set("APP_BASE_URL" => "https://app.acme.example")
    %w[app.acme.example post.acme.example POST.Acme.Example post.acme.example:8443 www.acme.example alias.acme.example second.acme.example].each do |host|
      ask :get, "/privacy", host
      assert_response :success, host
    end
  end

  test "every other host gets a bare 404 on every route" do
    paths = %w[/ /privacy /users/sign_in /account /api/v1/teams /mcp/messages /admin/avo /oauth/authorize /oauth/token
      /oauth/register /.well-known/oauth-protected-resource /.well-known/oauth-authorization-server /cable
      /rails/active_storage/blobs/x/y /webhooks/ses/sns /icon.svg /no-such-page /up/ /up.json /e/x /track/c/x]
    paths.product(%i[get head post]).push([@unsubscribe, :get], [@unsubscribe, :post], ["/up", :post]).each do |path, method|
      ask method, path, "evil.example"
      assert_refused "#{method} #{path}"
    end
    assert @subscriber.reload.subscribed
  end

  test "a forged host is refused whichever header carries it" do
    [
      ["evil.example"], ["post.acme.example.evil.example"], ["evilpost.acme.example"], ["sub.post.acme.example"],
      ["post.acme.example."], ["203.0.113.7"], ["203.0.113.7:3000"], ["[::1]:3000"], [""], [" "],
      ["post.acme.example, evil.example"], ["evil.example, post.acme.example"], ["post.acme.example@evil.example"],
      ["post.acme.example:80:80"], ["post.acme.example\nevil.example"],
      ["post.acme.example", "evil.example"], ["evil.example", "post.acme.example"], ["evil.example", "evil.example"],
      ["post.acme.example", "post.acme.example, evil.example"], ["post.acme.example", "evil.example:443"]
    ].each do |host, forwarded|
      ask :get, "/privacy", host, {"X-Forwarded-Host" => forwarded}.compact
      assert_refused [host, forwarded].inspect
    end
  end

  test "a request with no Host header at all is refused" do
    env = Rack::MockRequest.env_for("/privacy")
    env.delete("HTTP_HOST")
    assert_equal 404, app.call(env).first
  end

  test "the health check answers on any host" do
    ["10.0.0.4:3000", "evil.example", "", "post.acme.example"].product(%i[get head]).each do |host, method|
      ask method, "/up", host
      assert_response :success, host
    end
  end

  test "sign-in metadata names BASE_URL on every host, whatever the headers say" do
    %w[post.acme.example post.acme.example:8443 alias.acme.example www.acme.example].each do |host|
      assert_equal BASE, metadata(host)
      assert_equal BASE, metadata(host, "Forwarded" => "host=evil.example", "X-Forwarded-Port" => "1234")

      ask :get, "/.well-known/oauth-authorization-server", host
      body = response.parsed_body
      assert_equal BASE, body["issuer"]
      %w[authorize token register].zip(%w[authorization token registration]).each do |path, name|
        assert_equal "#{BASE}/oauth/#{path}", body["#{name}_endpoint"]
      end

      ask :post, "/mcp/messages", host
      assert_response :unauthorized
      assert_equal %(Bearer resource_metadata="#{BASE}/.well-known/oauth-protected-resource"), response.headers["www-authenticate"]
    end
  end

  test "BASE_URL's port is kept and its usual port is dropped" do
    set("BASE_URL" => "https://post.acme.example:8443/")
    assert_equal "https://post.acme.example:8443", metadata("post.acme.example")
    ask :get, "/account/campaigns", "second.acme.example"
    assert_equal "https://second.acme.example:8443/account", response.location

    set("BASE_URL" => "https://POST.acme.example:443")
    assert_equal BASE, metadata("post.acme.example")
  end

  test "a redirect can't pick up a host or port from the request" do
    ["post.acme.example:1234", "POST.acme.example"].each do |host|
      ask :get, "/account/campaigns", host, "Forwarded" => "host=evil.example", "X-Forwarded-Port" => "1234"
      assert_equal "#{BASE}/account", response.location
      ask :get, "/oauth/authorize?client_id=x", host
      assert_redirected_to "#{BASE}/users/sign_in?return_url=#{CGI.escape("#{BASE}/oauth/authorize?client_id=x")}"
    end
  end

  test "what other code reads the host from is set too" do
    seen = nil
    AllowedHosts::UseConfiguredAddress.new(->(env) { seen = Rack::Request.new(env) }).call(
      "action_dispatch.authorized_host" => "Alias.acme.example", "HTTP_HOST" => "Alias.acme.example:99", "HTTPS" => "on",
      "HTTP_FORWARDED" => "host=evil.example", "HTTP_X_FORWARDED_HOST" => "evil.example,  ", "HTTP_X_FORWARDED_PORT" => "99"
    )
    assert_equal "https://alias.acme.example", seen.base_url
    assert_equal 443, seen.port
  end

  test "public pages name BASE_URL when there is no marketing site" do
    set("MARKETING_BASE_URL" => nil)
    ask :get, "/facts", "alias.acme.example"
    assert_select %(link[rel=canonical][href="#{BASE}/facts"])
    assert_select %(meta[property="og:image"][content="#{BASE}/og-default.png"])
    assert_includes response.body, "#{BASE}/mcp/messages"
    refute_includes response.body, "alias.acme.example"

    %w[/robots.txt /sitemap.xml /llms.txt].each do |path|
      ask :get, path, "alias.acme.example"
      assert_includes response.body, BASE, path
      refute_includes response.body, "alias.acme.example", path
    end
  end

  test "the marketing guide names BASE_URL for connecting an AI client" do
    ask :get, "/guides/send-newsletter-from-claude", "www.acme.example"
    assert_includes response.body, "#{BASE}/mcp/messages"
  end

  test "the Sync setup page and the Amazon webhook name BASE_URL" do
    user = create(:onboarded_user)
    user.current_team.create_ses_configuration!(region: "us-east-1", encrypted_access_key_id: "AKIATEST", encrypted_secret_access_key: "test")
    sign_in user
    ask :get, "/account/teams/#{user.current_team.to_param}/developers", "alias.acme.example"
    assert_response :success
    assert_equal BASE, response.body[/c\.base_url\s+= "(.*)"/, 1]

    ask :get, "/account/teams/#{user.current_team.to_param}/email_sending", "alias.acme.example"
    assert_includes response.body, "#{BASE}/webhooks/ses/sns"
  end

  test "a team's own host asks on GET, and unsubscribes on POST" do
    ask :get, @unsubscribe, TEAM_HOST
    assert_response :success
    # Relative, so that the button stays on that host.
    assert_select "form[action='#{@unsubscribe}'] button", "Unsubscribe"
    assert @subscriber.reload.subscribed

    ask :post, @unsubscribe, "#{TEAM_HOST.upcase}:443"
    assert_response :success
    refute @subscriber.reload.subscribed
  end

  test "a team's host loads what its unsubscribe page needs" do
    ask :get, @unsubscribe, TEAM_HOST
    files = css_select("link[href^='/'], script[src^='/'], img[src^='/']").map { |tag| tag["href"] || tag["src"] }
    assert_includes files, "/icon.svg"
    files.each do |file|
      ask :get, file, TEAM_HOST
      refute_bare_404 file
    end
  end

  test "a team's host serves tracking and email images" do
    ask :get, "/track/o/x.gif", TEAM_HOST
    assert_equal "image/gif", response.media_type

    # There is no root page on this host to fall back to.
    ask :get, "/track/c/broken", TEAM_HOST
    assert_equal "#{BASE}/", response.location

    image = @team.email_images.new(content_type: "image/png", byte_size: 123, original_filename: "test-logo.png")
    image.file.attach(io: File.open(file_fixture("test-logo.png")), filename: "test-logo.png", content_type: "image/png")
    image.save!
    ask :get, URI(image.public_url).path, TEAM_HOST
    assert_equal TEAM_HOST, URI(response.location).host
    ask :get, URI(response.location).request_uri, TEAM_HOST
    assert_response :success
    assert_equal "image/png", response.media_type
  end

  test "a team's host gets the bare 404 for everything else" do
    %w[/ /users/sign_in /account /api/v1/teams /mcp/messages /admin/avo /oauth/authorize /oauth/register /cable /privacy
      /webhooks/ses/sns /.well-known/oauth-protected-resource /rails/active_storage/direct_uploads /unsubscribe
      /robots.txt /../Gemfile /.keep /track /trackers].product(%i[get head post]).each do |path, method|
      ask method, path, TEAM_HOST
      assert_refused "#{method} #{path}"
    end
    [[:post, "/track/o/x.gif"], [:post, "/e/x"], [:post, "/icon.svg"], [:put, "/rails/active_storage/disk/x"], [:delete, @unsubscribe]].each do |method, path|
      ask method, path, TEAM_HOST
      assert_refused "#{method} #{path}"
    end
  end

  test "a host the team used before still answers for emails already sent, and for nothing else" do
    @team.ses_configuration.update!(unsubscribe_host: "new.brand.example")
    [TEAM_HOST, "new.brand.example"].each do |host|
      ask :get, @unsubscribe, host
      assert_response :success
      ask :get, "/account", host
      assert_refused host
    end
  end

  test "a team's host can't lend its access to another name" do
    [["evil.example", TEAM_HOST], [TEAM_HOST, "evil.example"]].each do |host, forwarded|
      ask :post, @unsubscribe, host, "X-Forwarded-Host" => forwarded
      assert_refused [host, forwarded].inspect
    end
    ask :get, "/account", "post.acme.example", "X-Forwarded-Host" => TEAM_HOST
    assert_refused "account behind a team host"
    ask :get, @unsubscribe, "post.acme.example", "X-Forwarded-Host" => TEAM_HOST
    assert_response :success
  end

  test "only a recipient's request to a host not in the list looks for a team" do
    refute_team_query { ask :get, @unsubscribe, "post.acme.example" }
    refute_team_query { ask :get, "/privacy", "alias.acme.example" }
    refute_team_query { ask :get, "/users/sign_in", "evil.example" }
    refute_team_query { ask :get, "/up", "evil.example" }
    assert_equal 1, team_queries { ask :get, "/e/x", "evil.example" }.size
  end

  test "a value that can't work stops the boot and names the setting" do
    ["https://a.example", "a.example/path", "a.example:443", "*.a.example", ".a.example", "a.example,,b.example",
      "a.example,", ",", "a b.example", "a.example.", "a.example\nb.example", "[::1]", "s3cret@a.example"].each do |value|
      set("ALLOWED_HOSTS" => value)
      error = assert_raises(AllowedHosts::InvalidSetting, value) { AllowedHosts.validate! }
      assert_match(/\AALLOWED_HOSTS must/, error.message)
      refute_includes error.message, "s3cret"
    end
    set("ALLOWED_HOSTS" => "a.example, b_.example")
    assert_match(/Entry 2 /, assert_raises(AllowedHosts::InvalidSetting) { AllowedHosts.validate! }.message)
  end

  test "it needs a BASE_URL, and addresses it can read" do
    [nil, "", " "].each do |blank|
      set("BASE_URL" => blank)
      assert_match(/BASE_URL/, assert_raises(AllowedHosts::InvalidSetting) { AllowedHosts.validate! }.message)
    end
    set(SETTINGS)
    AllowedHosts::ADDRESS_SETTINGS.product(["post.acme.example", "ftp://a.example", "https://", "https://a.example/s3cret", "https://s3cret@a.example"]).each do |name, value|
      set(SETTINGS.merge(name => value))
      error = assert_raises(AllowedHosts::InvalidSetting, "#{name}=#{value}") { AllowedHosts.validate! }
      assert_match(/\A#{name} /, error.message)
      refute_includes error.message, "s3cret"
      # Off, nothing is checked.
      set("ALLOWED_HOSTS" => nil)
      AllowedHosts.validate!
    end
    set(SETTINGS)
    AllowedHosts.validate!
  end

  test "a boot with the setting guards the whole app, and a boot without it adds nothing" do
    script = <<~'RUBY'
      ask = lambda do |method, path, host, extra = {}|
        status, headers, _ = Rails.application.call(Rack::MockRequest.env_for(path, {method: method, "HTTP_HOST" => host}.merge(extra)))
        "#{status} #{headers["www-authenticate"]}#{headers["access-control-allow-origin"]}".strip
      end
      preflight = {"HTTP_ORIGIN" => "https://x.example", "HTTP_ACCESS_CONTROL_REQUEST_METHOD" => "GET"}
      puts "RESULT " + [
        Rails.application.middleware.count { |m| m.name == "AllowedHosts::UseConfiguredAddress" },
        ask.("GET", "/privacy", "evil.example"), ask.("GET", "/privacy", "post.acme.example"), ask.("GET", "/up", "10.0.0.4"),
        ask.("OPTIONS", "/api/v1/teams", "evil.example", preflight), ask.("OPTIONS", "/api/v1/teams", "post.acme.example", preflight),
        ask.("POST", "/mcp/messages", "alias.acme.example")
      ].join("|")
    RUBY
    challenge = ->(origin) { %(401 Bearer resource_metadata="#{origin}/.well-known/oauth-protected-resource") }
    assert_equal ["1", "404", "200", "200", "404", "200 *", challenge.call(BASE)], boot(SETTINGS, script)
    assert_equal ["0", "200", "200", "200", "200 *", "200 *", challenge.call("http://alias.acme.example")],
      boot(SETTINGS.merge("ALLOWED_HOSTS" => nil), script)
  end

  test "a boot with a bad value fails" do
    out, status = run_script(SETTINGS.merge("ALLOWED_HOSTS" => "*.acme.example"), "puts 1")
    refute status.success?
    assert_includes out, "ALLOWED_HOSTS must be host names"
  end

  private

  def set(settings) = settings.each { |key, value| ENV[key] = value }

  def ask(method, path, host, headers = {})
    process(method, path, headers: {"Host" => host, "HTTPS" => "on"}.merge(headers))
  end

  def metadata(host, headers = {})
    ask :get, "/.well-known/oauth-protected-resource", host, headers
    assert_response :success
    assert_equal [response.parsed_body["resource"]], response.parsed_body["authorization_servers"]
    response.parsed_body["resource"]
  end

  def assert_refused(what)
    assert_response :not_found, what
    assert_equal((request.request_method == "HEAD") ? "" : "Not Found\n", response.body, what)
    assert_equal %w[content-length content-type], response.headers.to_h.keys.map(&:downcase).sort, what
  end

  def refute_bare_404(what)
    refute_equal "Not Found\n", response.body, what
  end

  def team_queries(&block)
    capture_sql(&block).grep(/unsubscribe_host/)
  end

  def refute_team_query(&block)
    assert_empty team_queries(&block)
  end

  def capture_sql
    queries = []
    note = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(note, "sql.active_record") { yield }
    queries
  end

  def boot(settings, script)
    out, status = run_script(settings, script)
    assert status.success?, out
    out[/^RESULT (.*)$/, 1].split("|", -1)
  end

  def run_script(settings, script)
    Open3.capture2e(settings.merge("RAILS_ENV" => "test"), "bin/rails", "runner", script, chdir: Rails.root.to_s)
  end
end
