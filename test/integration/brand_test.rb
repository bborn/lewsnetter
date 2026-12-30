# frozen_string_literal: true

require "test_helper"
require "open3"

# Sets a made-up brand and looks for "Lewsnetter" in everything a self-hoster's
# users see: signed-in pages, sign-in, system emails, error pages and MCP.
# Billing, legal and marketing pages aren't covered yet.
class BrandTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  LOGO = "https://cdn.example.com/acme-logo.png"
  LOGO_DARK = "https://cdn.example.com/acme-logo-dark.png"
  ICON = "https://cdn.example.com/acme-icon.png"
  SETTINGS = {
    "BRAND_NAME" => "Acme Post",
    "BRAND_LOGO" => LOGO,
    "BRAND_LOGO_DARK" => LOGO_DARK,
    "BRAND_ICON" => ICON,
    "BRAND_EMAIL_BUTTON_COLOR" => "#FDE047",
    "BRAND_EMAIL_LINK_COLOR" => "#1D4ED8",
    "BRAND_SESSION_COOKIE" => "_acme_session",
    "BRAND_SOURCE_LINKS" => "false",
    "SUPPORT_EMAIL" => "help@acme.example",
    "LEWSNETTER_ABUSE_EMAIL" => "abuse@acme.example"
  }.freeze

  # Names of a published gem and of things in customers' AWS accounts. These
  # can't follow the brand.
  GEM_NAMES = %r{lewsnetter-rails|LewsnetterRails|LEWSNETTER_API_TOKEN|acts_as_lewsnetter_subscriber|Lewsnetter::UserMapper|initializers/lewsnetter\.rb|models/lewsnetter/user_mapper}
  AWS_NAMES = /lewsnetter-default|lewsnetter-ses\b/

  setup do
    @user = create(:onboarded_user, first_name: "Ada", last_name: "Reader")
    @team = @user.current_team
    @original_env = ENV.to_h.slice(*SETTINGS.keys)
    use_brand(SETTINGS)
  end

  teardown do
    SETTINGS.each_key { |key| ENV[key] = @original_env[key] }
    I18n.reload!
  end

  test "the logo starts the menu bar, and sits left of the menu button on phones" do
    sign_in @user
    ["BRAND_LOGO", "BRAND_NAME"].each do |key|
      use_brand(SETTINGS.slice(key))
      get account_team_path(@team)
      assert_select "a[href='/']", 2
      assert_select "a[href='/'].lg\\:hidden + button#mobile-menu-open", 1
      assert_select "a[href='/'] + nav a.menu-item", {minimum: 2, text: /Dashboard|Campaigns/}
      assert_select "a[href='/'] img.h-7", 4 if key == "BRAND_LOGO"
    end

    use_brand({})
    get account_team_path(@team)
    assert_select "a[href='/']", 0
    assert_select "nav a.menu-item--active", /Dashboard/
  end

  test "the stylesheet loads after ours, signed in and signed out" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.write("#{dir}/theme.css", ":root { --brand-link: #1D4ED8 }")
      ENV["BRAND_STYLESHEET"] = "/#{File.basename(dir)}/theme.css"
      get new_user_session_path
      assert_themed(dir)
      sign_in @user
      get account_team_path(@team)
      assert_themed(dir)
    end

    ENV.delete("BRAND_STYLESHEET")
    get account_team_path(@team)
    assert_match(/application\.light/, css_select("link[rel=stylesheet]").last["href"])
    assert_select "meta[name='theme-color']", 2
  ensure
    ENV.delete("BRAND_STYLESHEET")
  end

  test "system email buttons and links, as delivered" do
    colors = lambda do |mail|
      mail = mail.message
      Premailer::Rails::Hook.perform(mail)
      page = Nokogiri::HTML(html(mail))
      refute_match(/047BF8/i, page.to_s)
      page.at_css("a.button")["style"]
    end
    mails = -> { [EmailVerificationMailer.verify(@user), DeviseMailer.reset_password_instructions(@user, "token")] }

    mails.call.each do |mail|
      style = colors.call(mail)
      assert_match(/background-color: #FDE047/, style)
      assert_match(/(\A|; ?)color: #000000/, style)
      assert_match(/a \{\s*color: #1D4ED8/, html(mails.call.first))
    end

    use_brand({})
    mails.call.each do |mail|
      style = colors.call(mail)
      assert_match(/background-color: #C2410C/, style)
      assert_match(/(\A|; ?)color: #FFFFFF/, style)
    end
  end

  test "signed-in pages" do
    @team.update!(sequences_enabled: true)
    template = create(:email_template, team: @team)
    campaign = create(:campaign, team: @team, email_template: template)
    subscriber = create(:subscriber, team: @team)
    segment = create(:segment, team: @team)
    sender = create(:sender_address, team: @team)
    sequence = create(:sequence, team: @team)
    chat = @team.chats.create!(user: @user)
    sign_in @user

    [
      account_team_path(@team), edit_account_team_path(@team),
      edit_account_user_path(@user), account_team_memberships_path(@team),
      new_account_team_invitation_path(@team),
      account_team_campaigns_path(@team), new_account_team_campaign_path(@team),
      account_campaign_path(campaign), edit_account_campaign_path(campaign),
      account_team_subscribers_path(@team), new_account_team_subscriber_path(@team),
      account_subscriber_path(subscriber), new_account_team_subscribers_import_path(@team),
      account_team_segments_path(@team), new_account_team_segment_path(@team), account_segment_path(segment),
      account_team_email_templates_path(@team), account_email_template_path(template),
      account_team_sender_addresses_path(@team), account_sender_address_path(sender),
      account_team_sequences_path(@team), account_sequence_path(sequence),
      account_team_suppressions_path(@team),
      account_team_chats_path(@team), account_chat_path(chat),
      account_team_platform_applications_path(@team),
      account_team_webhooks_outgoing_endpoints_path(@team)
    ].each do |path|
      get path
      assert_response :success, path
      assert_branded path
      assert_select "a[href='/'] img[src=?]", LOGO, {minimum: 1}, path
    end

    get account_team_email_sending_path(@team)
    assert_response :success
    assert_branded "email sending", except: AWS_NAMES
    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_branded "email sending setup", except: AWS_NAMES
    assert_includes response.body, "Acme Post sends through your own AWS account"

    post account_team_create_sync_app_developers_path(@team)
    follow_redirect!
    assert_branded "developers", except: GEM_NAMES
    assert_includes response.body, "Acme Post sync ·"
    refute_includes response.body, "github.com"
  end

  test "email sending, once connected and when it needs a subscription" do
    @team.create_ses_configuration!(encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "secret", region: "us-east-1", status: "verified")
    sign_in @user
    get account_team_email_sending_path(@team)
    assert_branded "connected email sending", except: AWS_NAMES
    assert_includes response.body, "Acme Post will create the SNS topics"

    original = ENV["BILLING_EXEMPT_EMAILS"]
    ENV["BILLING_EXEMPT_EMAILS"] = ""
    ActionView::Base.define_method(:billing_enabled?) { true }
    @team.ses_configuration.destroy!
    get account_team_email_sending_path(@team)
    assert_branded "subscription notice", except: AWS_NAMES
    assert_includes response.body.squish, "The rest of Acme Post"
  ensure
    ENV["BILLING_EXEMPT_EMAILS"] = original if original
    ActionView::Base.remove_method(:billing_enabled?) if ActionView::Base.method_defined?(:billing_enabled?, false)
  end

  test "API docs stay readable whatever punctuation the name has" do
    ["Acme: Post", "- Acme", "*Acme", "@Acme", "&Acme", "!Acme", "%Acme", "Acme #1 Post", "Tom's & Co", "'Acme'", "Acme:", "? Acme", "[Acme]", "Café 日本 📮"].each do |name|
      use_brand("BRAND_NAME" => name)
      get "/api/v1/openapi.yaml"
      assert_equal "#{name} API", YAML.safe_load(response.body, aliases: true).dig("info", "title")
    end

    use_brand({})
    get "/api/v1/openapi.yaml"
    assert_includes response.body, "\n  title: Lewsnetter API\n"
  end

  test "operator dashboard" do
    original = ENV["DEVELOPER_EMAILS"]
    ENV["DEVELOPER_EMAILS"] = @user.email
    sign_in @user
    get "/admin/avo/home"
    assert_response :success
    assert_branded "operator dashboard"
  ensure
    ENV["DEVELOPER_EMAILS"] = original
  end

  test "sign-in pages show the logo, the icon and no link to the source" do
    [new_user_session_path, new_user_password_path, new_user_registration_path].each do |path|
      get path
      follow_redirect! if response.redirect?
      assert_response :success, path
      assert_branded path
      assert_select "img[src=?]", LOGO
      assert_select "img[src=?]", LOGO_DARK
      assert_select "link[rel~=icon]", count: 1
      assert_select "link[rel=icon][href=?]", ICON
      assert_select "link[rel=apple-touch-icon]", count: 1
      refute_includes response.body, "github.com"
    end
  end

  test "a name on its own shows as text, without our logo or icon" do
    use_brand("BRAND_NAME" => "Acme & Sons", "BRAND_SOURCE_LINKS" => "false")

    get new_user_session_path
    assert_branded "sign-in"
    assert_select "a.group span", "Acme & Sons"
    assert_select "link[rel~=icon]", count: 1
    assert_select "link[rel=icon][href='data:,']"
    assert_select "link[rel=apple-touch-icon]", count: 0

    mail = UserMailer.welcome(@user)
    assert_equal "Welcome to Acme & Sons!", mail.subject
    assert_includes html(mail), "The Acme &amp; Sons Team"
    assert_empty mail.attachments
  end

  # Catches strings no page above happens to show. Billing keeps our name for now.
  test "translations outside billing" do
    flatten = ->(value, key = nil) {
      value.is_a?(Hash) ? value.flat_map { |k, v| flatten.call(v, [key, k].compact.join(".")) } : [[key, value]]
    }
    # A proc prints as its file path, which can hold the name of the checkout.
    table = flatten.call(I18n.t(".", locale: :en)).reject { |_, value| value.is_a?(Proc) }
    assert_operator table.size, :>, 1000
    named = table.select { |_, text| text.to_s.gsub(AWS_NAMES, "").match?(/lewsnetter/i) }.map(&:first)
    assert_empty named.grep_v(/billing/) - ["application.key"]
  end

  # The rest of the public pages keep our name for now.
  test "the site name link previews show" do
    get "/privacy"
    assert_select "meta[property='og:site_name'][content='Acme Post']"
  end

  test "consent page, unsubscribe page and API docs" do
    subscriber = create(:subscriber, team: @team)
    get "/unsubscribe/#{subscriber.to_signed_global_id(for: "unsubscribe", expires_in: nil)}"
    assert_branded "unsubscribe"
    post request.path
    assert_branded "unsubscribed"

    get "/api/v1/openapi.yaml"
    assert_response :success
    assert_branded "API docs", except: GEM_NAMES

    app = create(:platform_application, team: @team, redirect_uri: "https://client.example/callback")
    sign_in @user
    get "/oauth/authorize", params: {client_id: app.uid, redirect_uri: app.redirect_uri, response_type: "code", scope: "read"}
    assert_includes [200, 302], response.status
    assert_branded "consent"
  end

  test "system emails" do
    invited = @team.memberships.create!(user_email: "new@acme.example")
    invitation = @team.invitations.create!(email: "new@acme.example", from_membership: @user.memberships.first, membership: invited)
    endpoint = create(:webhooks_outgoing_endpoint, team: @team, name: "Orders")

    mails = {
      welcome: UserMailer.welcome(@user),
      invited: UserMailer.invited(invitation.uuid),
      reset_password: DeviseMailer.reset_password_instructions(@user, "token"),
      unlock: DeviseMailer.unlock_instructions(@user, "token"),
      verify_email: EmailVerificationMailer.verify(@user),
      email_changed: DeviseMailer.email_changed(@user),
      password_change: DeviseMailer.password_change(@user),
      webhook_limit: Webhooks::Outgoing::EndpointMailer.deactivation_limit_reached(endpoint),
      webhook_off: Webhooks::Outgoing::EndpointMailer.deactivated(endpoint)
    }
    mails.each do |name, mail|
      assert html(mail).present?, "#{name} rendered nothing"
      refute_match(/lewsnetter/i, mail.header.to_s, "#{name} headers")
      refute_match(/lewsnetter/i, html(mail), "#{name} body")
      refute_match(/lewsnetter/i, mail.text_part.decoded, "#{name} text") if mail.text_part
      assert_equal "Acme Post <help@acme.example>", mail[:from].to_s, name
      assert_includes html(mail), LOGO, name
      assert_empty mail.attachments, name
    end
  end

  test "emails show our name when no brand is set" do
    use_brand({})

    [UserMailer.welcome(@user), DeviseMailer.reset_password_instructions(@user, "token"),
      EmailVerificationMailer.verify(@user)].each do |mail|
      assert_masthead_text "Lewsnetter.", mail
      assert_empty mail.attachments
    end
  end

  test "a mounted logo is attached to emails" do
    use_brand("BRAND_NAME" => "Acme Post", "BRAND_LOGO" => "/icon.png")

    mail = UserMailer.welcome(@user)
    attachment = mail.attachments.sole
    assert_equal File.binread(Rails.public_path.join("icon.png")), attachment.body.decoded
    assert_includes html(mail), "cid:#{attachment.cid}"
  end

  test "emails show the name as text when the logo can't be shown" do
    use_brand("BRAND_LOGO" => "/icon.svg")
    assert_masthead_text "Lewsnetter.", UserMailer.welcome(@user)

    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      FileUtils.cp(Rails.public_path.join("icon.png"), "#{dir}/logo.png")
      use_brand("BRAND_NAME" => "Acme Post", "BRAND_LOGO" => "/#{File.basename(dir)}/logo.png")
      FileUtils.rm("#{dir}/logo.png")
      assert_masthead_text "Acme Post", UserMailer.welcome(@user)
    end
  end

  test "SES test email" do
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    original = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team| client }
    Ses::TestSender.new(team: @team, sender_address: create(:sender_address, team: @team), to_email: "me@acme.example").call

    request = client.api_requests.find { |r| r[:operation_name] == :send_email }
    simple = request.dig(:params, :content, :simple)
    assert_equal "Acme Post is wired up", simple.dig(:subject, :data)
    refute_match(/lewsnetter/i, simple.to_s)
  ensure
    Ses::ClientFor.define_singleton_method(:call, original)
  end

  test "a new team's sample campaign" do
    original = ENV.delete("LEWSNETTER_SKIP_SEEDING")
    Teams::SampleDataSeeder.call(@team)
    assert_equal "Hello from Acme Post 👋", @team.campaigns.sole.subject
    refute_match(/lewsnetter/i, @team.campaigns.sole.attributes.to_s)
  ensure
    ENV["LEWSNETTER_SKIP_SEEDING"] = original
  end

  test "error pages" do
    config = Rails.application.env_config
    original = config["action_dispatch.show_detailed_exceptions"]
    config["action_dispatch.show_detailed_exceptions"] = false
    get "/no-such-page"
    assert_response :not_found
    assert_branded "404"
    assert_select "title", /Acme Post/
    assert_select "header img[src=?]", LOGO
    assert_select "link[rel=icon][href=?]", ICON

    %w[400 404 406 422 500].each do |status|
      _, headers, body = error_page(status)
      refute_match(/lewsnetter/i, headers.to_s + body.join, status)
      assert_includes body.join, LOGO if %w[404 422 500].include?(status)
    end
  ensure
    config["action_dispatch.show_detailed_exceptions"] = original
  end

  test "error pages go out byte for byte when no brand is set" do
    use_brand({})

    %w[404 422 500].each do |status|
      _, headers, body = error_page(status)
      file = Rails.public_path.join("#{status}.html").read
      assert_equal file, body.join
      assert_equal file.bytesize.to_s, headers["content-length"]
    end
  end

  test "MCP name, tools and skills, and the in-app agent" do
    token = Doorkeeper::AccessToken.create!(resource_owner_id: @user.id, scopes: "read write delete",
      application: create(:platform_application, team: @team), token: SecureRandom.hex)
    headers = {"Authorization" => "Bearer #{token.token}", "Content-Type" => "application/json"}
    call = lambda do |method, params = {}|
      post "/mcp/messages", params: {jsonrpc: "2.0", id: 1, method:, params:}.to_json, headers: headers
      assert_response :success
      assert_branded method, except: GEM_NAMES
      response.parsed_body["result"]
    end

    with_fresh_mcp_server do
      result = call.call("initialize", {protocolVersion: "2025-06-18", capabilities: {}, clientInfo: {name: "t", version: "1"}})
      assert_equal "acme-post", result.dig("serverInfo", "name")
      call.call("tools/list")
      skills = call.call("resources/list")["resources"]
      assert_operator skills.size, :>=, 5
      skills.each do |skill|
        content = call.call("resources/read", {uri: skill["uri"]}).dig("contents", 0, "text")
        refute_match(/skill render error/, content)
      end
    end

    context = Mcp::Tool::Context.new(user: @user, team: @team)
    refute_match(/lewsnetter/i, Chats::Runner.allocate.send(:instructions, context))
  end

  # The cookie name and Avo's logo are fixed at boot, so this needs a boot of
  # its own.
  test "an app started with the brand" do
    script = <<~RUBY
      # As in production: the sign-in form's CSRF token goes in the session.
      ActionController::Base.allow_forgery_protection = true
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.get "/users/sign_in"
      puts "RESULT " + {status: session.response.status, headers: session.response.headers.to_h,
        body: session.response.body, avo: Avo.configuration.branding.logo}.to_json
    RUBY
    out, status = Open3.capture2e(SETTINGS.merge("RAILS_ENV" => "test"), "bin/rails", "runner", script, chdir: Rails.root.to_s)
    assert status.success?, out
    result = JSON.parse(out[/^RESULT (.*)$/, 1])

    assert_equal 200, result["status"]
    assert_match(/\b_acme_session=/, result["headers"].to_s)
    refute_match(/lewsnetter/i, result["headers"].to_s)
    refute_match(/lewsnetter/i, result["body"])
    assert_equal LOGO, result["avo"]
  end

  private

  def use_brand(settings)
    SETTINGS.each_key { |key| ENV[key] = settings[key] }
    Brand.validate!
    I18n.reload!
  end

  # This process booted without the brand, so its cookie still has the default
  # name. The boot test checks the cookie.
  def assert_branded(what, except: nil)
    body = except ? response.body.gsub(except, "") : response.body
    refute_match(/.{0,60}lewsnetter.{0,60}/i, body, "#{what} body")
    headers = response.headers.to_h.to_s.gsub(Rails.application.config.session_options[:key], "")
    refute_match(/lewsnetter/i, headers, "#{what} headers")
  end

  def assert_themed(dir)
    assert_match(%r{\A/#{File.basename(dir)}/theme\.css\?v=\d+\z}, css_select("link[rel=stylesheet]").last["href"])
    # It has our orange, which a phone would paint around the page.
    assert_select "meta[name='theme-color']", 0
  end

  def error_page(status)
    Rails.application.config.exceptions_app.call("PATH_INFO" => "/#{status}", "REQUEST_METHOD" => "GET", "HTTP_ACCEPT" => "text/html")
  end

  def assert_masthead_text(name, mail)
    masthead = Nokogiri::HTML(html(mail)).at_css(".email-masthead_name")
    assert_equal name, masthead.text.strip
    assert_empty masthead.css("img")
    assert_empty mail.attachments
  end

  def html(mail)
    (mail.html_part || mail).body.decoded.force_encoding("UTF-8")
  end

  def with_fresh_mcp_server
    names = %i[@instance @rack_app]
    originals = names.map { |name| Mcp::Server.instance_variable_get(name) }
    names.each { |name| Mcp::Server.instance_variable_set(name, nil) }
    yield
  ensure
    names.zip(originals) { |name, value| Mcp::Server.instance_variable_set(name, value) }
  end
end
