# frozen_string_literal: true

require "test_helper"

# Every route says what kind of host it is for. A new one that isn't covered
# here fails, so somebody decides. `recipient` is what a customer's host
# answers when ALLOWED_HOSTS is set: no sign-in, no cookie, no script. It goes
# with AllowedHosts::RECIPIENT_PATHS.
class RouteHostsTest < ActiveSupport::TestCase
  FILE = "test/integration/route_hosts_test.rb"
  # A path, or with a slash at the end everything under it.
  KINDS = {
    app: %w[
      /.well-known/ /_system_test_entrypoint /account /account/ /admin/ /api/ /check/ /developers/ /docs/showcase /invitation /mailkick /mcp /oauth/
      /rails/action_mailbox/ /rails/active_storage/blobs/ /rails/active_storage/direct_uploads /rails/active_storage/representations/
      /rails/conductor/ /recede_historical_location /refresh_historical_location /resume_historical_location
      /testing/ /users /users/ /verify_email /webhooks/
    ],
    site: %w[/ /acceptable-use /data/ /dpa /facts /guides /guides/ /llms.txt /pricing /privacy /robots.txt /sitemap.xml /terms],
    recipient: %w[/confirm/ /e/ /f/ /rails/active_storage/disk/ /track/ /unsubscribe/],
    any: %w[/up]
  }.freeze

  setup { Rails.application.reload_routes_unless_loaded }

  test "every route has one kind of host" do
    unknown = paths.select { |path| kinds_of(path).empty? }
    assert_empty unknown, <<~TEXT.chomp(".\n")
      These routes have no kind of host yet. In #{FILE}, add each to one list in KINDS:
      #{unknown.map { |path| "  #{path.sub(/[:*(].*/, "")}" }.uniq.join("\n")}
      app:       the signed-in app, the API, webhooks. Pick this one if you're not sure.
      site:      the public website.
      recipient: opened from an email by the person it was sent to. Also add it to RECIPIENT_PATHS in lib/allowed_hosts.rb.
      any:       every host, like the health check.
      An entry with a slash at the end covers everything under it.
    TEXT

    paths.each do |path|
      assert_equal 1, kinds_of(path).size, "#{path} is in more than one list of KINDS in #{FILE}: #{kinds_of(path).join(", ")}. Keep one."
    end
  end

  test "a customer's host answers the recipient routes and no others" do
    paths.each do |path|
      open = path == AllowedHosts::HEALTH_CHECK || path.start_with?(*AllowedHosts::RECIPIENT_PATHS)
      assert_equal kinds_of(path).intersect?(%i[recipient any]), open,
        "#{path}: KINDS in #{FILE} and RECIPIENT_PATHS in lib/allowed_hosts.rb don't agree. A route for people who got an email belongs in both, any other in neither."
    end
  end

  private

  def paths = Rails.application.routes.routes.reject(&:internal).map { |route| route.path.spec.to_s.delete_suffix("(.:format)") }.uniq

  def kinds_of(path)
    KINDS.select { |_, known| known.any? { |entry| path == entry || (entry.size > 1 && entry.end_with?("/") && path.start_with?(entry)) } }.keys
  end
end
