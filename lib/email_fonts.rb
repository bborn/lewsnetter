# frozen_string_literal: true

# Serves the web fonts of block emails (lib/email_fonts/files) at /fonts/. The
# people who open an email load them, on the team's link host or the app's own,
# so this comes before the log, cookies, the session and the database: nothing
# about who asked is read or kept.
#
# A file's name has a fingerprint of what is in it, so it never changes. Emails
# that were sent point at it, so it never goes away either: see published.txt.
#
# Required from config/application.rb and kept out of the autoloader, like
# AllowedHosts.
class EmailFonts
  PATH = "/fonts/"
  FILES = File.expand_path("email_fonts/files", __dir__)
  # A mail app opens an email on an address of its own, so any site may load a
  # font. It is always said, also when nobody asks: a cache in between keeps one
  # answer for everybody.
  HEADERS = {
    "content-type" => "font/woff2",
    "cache-control" => "public, max-age=31536000, immutable",
    "access-control-allow-origin" => "*",
    "cross-origin-resource-policy" => "cross-origin",
    "x-content-type-options" => "nosniff"
  }.freeze

  def initialize(app)
    @app = app
    @files = Dir[File.join(FILES, "*.woff2")].to_h { |file| [PATH + File.basename(file), File.binread(file).freeze] }.freeze
  end

  def call(env)
    path = env["PATH_INFO"].to_s
    return @app.call(env) unless path.start_with?(PATH) && %w[GET HEAD].include?(env["REQUEST_METHOD"])

    # While a new release rolls out, the old one may be asked for a new font.
    font = @files[path]
    return [404, {"content-type" => "text/plain", "cache-control" => "no-store"}, []] unless font

    [200, HEADERS.merge("content-length" => font.bytesize.to_s), (env["REQUEST_METHOD"] == "HEAD") ? [] : [font]]
  end
end
