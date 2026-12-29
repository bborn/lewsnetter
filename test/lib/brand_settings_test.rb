# frozen_string_literal: true

require "test_helper"
require "open3"

class BrandSettingsTest < ActiveSupport::TestCase
  KEYS = %w[BRAND_NAME BRAND_LOGO BRAND_LOGO_DARK BRAND_ICON BRAND_SENDER_NAME BRAND_MCP_NAME
    BRAND_STYLESHEET BRAND_EMAIL_BUTTON_COLOR BRAND_EMAIL_LINK_COLOR
    BRAND_SESSION_COOKIE BRAND_SOURCE_LINKS LEWSNETTER_COMPANY SOURCE_REPO_URL SUPPORT_EMAIL].freeze

  setup do
    @original = ENV.to_h.slice(*KEYS)
    KEYS.each { |key| ENV.delete(key) }
  end

  teardown { KEYS.each { |key| ENV[key] = @original[key] } }

  test "with nothing set, every value is what it was before there were settings" do
    Brand.validate!
    assert_equal "Lewsnetter", Brand.name
    assert_equal "lewsnetter", Brand.mcp_server_name
    assert_equal "_lewsnetter_session", Brand.session_cookie_name
    assert_equal "https://github.com/bborn/lewsnetter", Brand.source_repo_url
    assert Brand.source_links?
    assert_nil Brand.logo
    assert_nil Brand.logo_dark
    assert_nil Brand.icon
    assert_nil Brand.stylesheet
    assert_nil Brand.sender_name
    assert_equal Brand.support_email, Brand.email_from
  end

  test "an empty setting counts as not set" do
    set "BRAND_NAME" => "  ", "BRAND_LOGO" => ""
    Brand.validate!
    assert_equal "Lewsnetter", Brand.name
    assert_nil Brand.logo
  end

  test "the name covers the sender and MCP names, but never the cookie" do
    set "BRAND_NAME" => "Acme Post", "SUPPORT_EMAIL" => "help@acme.example"
    assert_equal "Acme Post <help@acme.example>", Brand.email_from
    assert_equal "acme-post", Brand.mcp_server_name
    assert_equal "_lewsnetter_session", Brand.session_cookie_name

    set "BRAND_SENDER_NAME" => "Acme Accounts", "BRAND_MCP_NAME" => "acme"
    assert_equal "Acme Accounts <help@acme.example>", Brand.email_from
    assert_equal "acme", Brand.mcp_server_name
  end

  test "the sender name replaces one already in the support address" do
    set "BRAND_SENDER_NAME" => "Acme, Inc.", "SUPPORT_EMAIL" => "Old Name <help@acme.example>"
    from = Mail::Address.new(Brand.email_from)
    assert_equal ["Acme, Inc.", "help@acme.example"], [from.display_name, from.address]
  end

  test "a name with no Latin letters still gives MCP clients a name" do
    set "BRAND_NAME" => "日本"
    assert_equal "newsletter", Brand.mcp_server_name
  end

  test "LEWSNETTER_COMPANY names the app unless BRAND_NAME does" do
    set "LEWSNETTER_COMPANY" => "Acme"
    assert_equal "Acme", Brand.name
    set "BRAND_NAME" => "Acme Post"
    assert_equal "Acme Post", Brand.name
  end

  test "LEWSNETTER_COMPANY never stops the boot, and is passed over when it can't be a name" do
    ['Acme "Labs" LLC', "Acme #{"and Sons " * 10}", "%{team_name}", "<Acme>", "Acme\nPost"].each do |company|
      set "LEWSNETTER_COMPANY" => company
      Brand.validate!
      assert_equal "Lewsnetter", Brand.name, company
      refute Brand.custom_name?
      assert_nil Brand.sender_name
    end
  end

  # Ruby picks the encoding of the environment when it starts. In a C locale
  # it hands over raw bytes, which can't be joined to other text.
  test "names outside ASCII work in a C locale, and a stray byte doesn't stop the boot" do
    script = 'Brand.validate!; print "\\u2014 " + Brand.name'
    {"C" => "Café", "C.UTF-8" => "Café\xFF"}.each do |locale, company|
      out, err, status = Open3.capture3({"LC_ALL" => locale, "LEWSNETTER_COMPANY" => company},
        RbConfig.ruby, "-r./lib/brand", "-e", script, chdir: Rails.root.to_s)
      assert status.success?, err
      assert_equal "— Café", out.dup.force_encoding("UTF-8")
    end
  end

  test "a support address that can't take a sender name is used as it is" do
    set "LEWSNETTER_COMPANY" => "Acme", "SUPPORT_EMAIL" => "Acme (Help <help@acme.example>"
    assert_equal "Acme (Help <help@acme.example>", Brand.email_from
  end

  test "a mounted file's address changes with the file, and emails get its path" do
    set "BRAND_LOGO" => "/icon.png"
    Brand.validate!
    assert_match(%r{\A/icon\.png\?v=\d+\z}, Brand.logo)
    assert_equal Brand.logo, Brand.logo_dark
    assert_equal Rails.public_path.join("icon.png").to_s, Brand.email_logo
  end

  # Every system email attaches it, and SES refuses messages over 40 MB, so a
  # huge logo would stop password resets.
  test "refuses a mounted logo too big to attach to every email" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.binwrite("#{dir}/logo.png", "0" * (Brand::MAX_EMAIL_LOGO_BYTES + 1))
      set "BRAND_LOGO" => "/#{File.basename(dir)}/logo.png"
      error = assert_raises(Brand::InvalidSetting) { Brand.validate! }
      assert_match(/BRAND_LOGO .* 1 MB/, error.message)

      File.binwrite("#{dir}/logo.png", "0" * Brand::MAX_EMAIL_LOGO_BYTES)
      Brand.validate!
    end
  end

  test "a big SVG logo is fine, because emails leave it out" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.binwrite("#{dir}/logo.svg", "0" * (Brand::MAX_EMAIL_LOGO_BYTES + 1))
      set "BRAND_LOGO" => "/#{File.basename(dir)}/logo.svg"
      Brand.validate!
    end
  end

  test "refuses a link to a file outside public/" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      name = File.basename(dir)
      File.symlink(Rails.root.join("config/database.yml"), "#{dir}/file.png")
      %w[BRAND_LOGO BRAND_ICON].each do |key|
        set key => "/#{name}/file.png"
        error = assert_raises(Brand::InvalidSetting) { Brand.validate! }
        assert_match(/#{key} .* outside/, error.message)
        set key => nil
      end

      # A folder that is a link, with an image in it that isn't.
      Dir.mktmpdir do |outside|
        FileUtils.cp(Rails.public_path.join("icon.png"), "#{outside}/logo.png")
        File.symlink(outside, "#{dir}/elsewhere")
        set "BRAND_LOGO" => "/#{name}/elsewhere/logo.png"
        assert_raises(Brand::InvalidSetting) { Brand.validate! }
      end

      File.symlink(Rails.public_path.join("icon.png"), "#{dir}/inside.png")
      set "BRAND_LOGO" => "/#{name}/inside.png"
      Brand.validate!
    end
  end

  test "an SVG logo is left out of emails" do
    set "BRAND_LOGO" => "/icon.svg"
    assert_nil Brand.email_logo
    set "BRAND_LOGO" => "https://cdn.example.com/logo.svg?v=2"
    assert_nil Brand.email_logo
  end

  test "refuses images that aren't an https URL or an image file in public" do
    ["http://cdn.example.com/logo.png", "https://", "javascript:alert(1)", "data:image/png;base64,AA",
      "//cdn.example.com/logo.png", "/../config/master.png", "/.hidden/logo.png", "/404.html", "logo.png",
      "https://user:pass@cdn.example.com/logo.png", "/icon.png\n<script>", "/brand/missing.png"].each do |value|
      set "BRAND_LOGO" => value
      error = assert_raises(Brand::InvalidSetting, value) { Brand.validate! }
      assert_match(/BRAND_LOGO/, error.message)
    end
  end

  test "refuses other settings that can't work" do
    {
      "BRAND_NAME" => "<b>Acme</b>", "BRAND_SENDER_NAME" => "Acme\r\nBcc: x@example.com",
      "BRAND_MCP_NAME" => "acme post",
      "BRAND_SESSION_COOKIE" => "acme;session", "BRAND_SOURCE_LINKS" => "no",
      "BRAND_LOGO_DARK" => "/icon.png",
      "BRAND_EMAIL_BUTTON_COLOR" => "red; } body { display: none", "BRAND_EMAIL_LINK_COLOR" => "#FFF"
    }.each do |key, value|
      KEYS.each { |k| ENV.delete(k) }
      set key => value
      error = assert_raises(Brand::InvalidSetting, key) { Brand.validate! }
      assert_match(/#{key}/, error.message)
    end
  end

  test "a mounted stylesheet's address changes with the file" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.write("#{dir}/theme.css", ":root {}")
      set "BRAND_STYLESHEET" => "/#{File.basename(dir)}/theme.css"
      Brand.validate!
      assert_match(%r{\A/#{File.basename(dir)}/theme\.css\?v=\d+\z}, Brand.stylesheet)
    end
  end

  test "refuses a stylesheet that isn't a CSS file in public" do
    Dir.mktmpdir("brand-test", Rails.public_path) do |dir|
      File.symlink(Rails.root.join("config/database.yml"), "#{dir}/outside.css")
      ["https://cdn.example.com/theme.css", "/../app/assets/stylesheets/application.css", "/brand/missing.css",
        "/icon.svg", "theme.css", "/a.css\n<script>", "/#{File.basename(dir)}/outside.css"].each do |value|
        set "BRAND_STYLESHEET" => value
        error = assert_raises(Brand::InvalidSetting, value) { Brand.validate! }
        assert_match(/BRAND_STYLESHEET/, error.message)
      end
    end
  end

  test "email buttons get a label that can be read" do
    assert_equal ["#C2410C", "#FFFFFF", "#C2410C"], [Brand.email_button_color, Brand.email_button_label_color, Brand.email_link_color]

    # White on #767676 is 4.54:1, on #777777 it is 4.48:1.
    {"#767676" => "#FFFFFF", "#777777" => "#000000", "#FDE047" => "#000000", "#1d4ed8" => "#FFFFFF"}.each do |color, label|
      set "BRAND_EMAIL_BUTTON_COLOR" => color
      Brand.validate!
      assert_equal label, Brand.email_button_label_color, color
    end
  end

  private

  def set(settings) = settings.each { |key, value| ENV[key] = value }
end
