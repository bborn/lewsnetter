# frozen_string_literal: true

require "open3"

# For integration tests of ALLOWED_HOSTS and CUSTOMER_DOMAIN: the settings are
# on for each test, and requests can say any host.
module HostSettings
  extend ActiveSupport::Concern

  KEYS = ["ALLOWED_HOSTS", "CUSTOMER_DOMAIN", "CUSTOMER_DOMAIN_RESERVED", *AllowedHosts::ADDRESS_SETTINGS].freeze
  SETTINGS = {
    "ALLOWED_HOSTS" => "alias.acme.example, Second.acme.example",
    "BASE_URL" => "https://post.acme.example",
    "APP_BASE_URL" => nil,
    "MARKETING_BASE_URL" => "https://www.acme.example/"
  }.freeze

  # The app behind the same middleware a boot with ALLOWED_HOSTS puts there.
  # Tests that boot for real check it does.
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

  included do
    setup do
      @original = ENV.to_h.slice(*KEYS)
      set(SETTINGS)
    end
    teardown { KEYS.each { |key| ENV[key] = @original[key] } }
  end

  def app = @app ||= Protected.new

  private

  def set(settings) = settings.each { |key, value| ENV[key] = value }

  def ask(method, path, host, headers = {})
    process(method, path, headers: {"Host" => host, "HTTPS" => "on"}.merge(headers))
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
