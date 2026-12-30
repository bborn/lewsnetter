require "test_helper"

# The fonts of block emails (EmailFonts). Emails that were sent point at them,
# so what is tested here is a promise to every one of those.
class EmailFontsTest < ActionDispatch::IntegrationTest
  PUBLISHED = Rails.root.join("lib/email_fonts/published.txt").readlines(chomp: true).to_h(&:split)

  test "every address that was ever published still gives the same file" do
    assert_operator PUBLISHED.size, :>=, 32
    PUBLISHED.each do |name, digest|
      assert_match(/\A[a-z-]+-[47]00i?-#{digest.first(12)}\.woff2\z/, name)
      get "/fonts/#{name}"
      assert_response :success, "#{name} is gone. Emails that were sent point at it."
      assert_equal digest, Digest::SHA256.hexdigest(response.body), "#{name} has changed. A new version needs a new name."
    end
  end

  test "every font an email can use is published, and nothing else is there" do
    used = Rails.root.join("app/javascript/email_blocks/font_files.js").read.scan(/"([^"]+\.woff2)"/).flatten
    assert_empty used - PUBLISHED.keys
    assert_equal PUBLISHED.keys.sort, Rails.root.join("lib/email_fonts/files").children.map { it.basename.to_s }.sort
  end

  test "each family has its licence, and none has a reserved name" do
    families = PUBLISHED.keys.map { it[/\A(.+)-[47]00/, 1] }.uniq
    families.each do |family|
      licence = Rails.root.join("lib/email_fonts/licences/#{family}.txt").read
      assert_includes licence, "SIL Open Font License, Version 1.1"
      refute_match(/reserved font name/i, licence.split("-----").first)
    end
  end

  test "any site may load one, it is kept for a year, and it sets no cookie" do
    name = PUBLISHED.keys.first
    [{}, {"Origin" => "https://mail.example.com"}].each do |headers|
      get "/fonts/#{name}", headers: headers
      assert_equal "*", response.headers["access-control-allow-origin"]
      assert_equal "public, max-age=31536000, immutable", response.headers["cache-control"]
      assert_equal "font/woff2", response.headers["content-type"]
      assert_nil response.headers["set-cookie"]
    end
    head "/fonts/#{name}"
    assert_response :success
    assert_empty response.body
  end

  test "nothing about who asked reaches the log or the database" do
    log = StringIO.new
    Rails.logger.broadcast_to(extra = ActiveSupport::Logger.new(log))
    queries = capture_sql_queries { get "/fonts/#{PUBLISHED.keys.first}", headers: {"X-Forwarded-For" => "203.0.113.9"} }
    assert_empty log.string
    assert_empty queries
    get "/up"
    assert_match(/up/, log.string)
  ensure
    Rails.logger.stop_broadcasting_to(extra)
  end

  test "anything else under /fonts/ isn't there, and a cache doesn't remember that" do
    ["nope.woff2", "", "../build.py", "%2e%2e/build.py", "published.txt"].each do |name|
      get "/fonts/#{name}"
      assert_response :not_found
    end
    get "/fonts/nope.woff2"
    assert_equal "no-store", response.headers["cache-control"]
  end

  private

  def capture_sql_queries(&)
    found = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { found << payload[:sql] }, "sql.active_record", &)
    found
  end
end
