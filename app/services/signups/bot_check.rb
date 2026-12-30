require "net/http"

module Signups
  # Cloudflare Turnstile, for forms without a confirmation email. It runs on a
  # page of ours at the app's own address (Signups::ChecksController), because a
  # Turnstile key only works on hosts somebody has listed with Cloudflare, and
  # teams bring their own.
  #
  # Every doubt is a no: an answer for another sign-up, one that was used
  # before, or no word from Cloudflare. The visitor then gets a button for the
  # confirmation email, so a no never loses anybody.
  class BotCheck
    ACTION = "signup"
    VERIFY = URI("https://challenges.cloudflare.com/turnstile/v0/siteverify")
    SECONDS = 3
    MOST = 2048

    class << self
      def keys = ServiceSettings.bot_check

      def on? = keys.present?

      # An app that others pay for never adds anybody unchecked. People who run it
      # for themselves may: docs/self-hosting.md warns them.
      def missing? = !on? && billing_enabled?

      # Where the page with the check is. Nil: on whatever host was asked.
      def origin
        address = ENV["BASE_URL"].to_s
        URI.parse(address).origin.downcase if address.match?(AllowedHosts::ADDRESS)
      end
    end

    def initialize(signup)
      @signup = signup
    end

    # Cloudflare hands it back with the answer, so an answer given for one
    # sign-up is no use for another, or for another form.
    def mark
      Signup.digest("signup-check:#{@signup.signup_form_id}:#{@signup.id}")
    end

    def passed?(answer, host:)
      return false unless answer.is_a?(String) && answer.present? && answer.length <= MOST

      result = ask(answer)
      return false unless result["success"] == true
      # Cloudflare's published test keys say nothing about where they were
      # used. Production doesn't start with them.
      return true if ServiceSettings::BOT_CHECK_TEST_SECRETS.include?(self.class.keys[:secret_key])

      result["action"] == ACTION && result["cdata"] == mark && result["hostname"].to_s.casecmp?(host)
    end

    private

    def ask(answer)
      reply = Net::HTTP.start(VERIFY.host, VERIFY.port, use_ssl: true, open_timeout: SECONDS, read_timeout: SECONDS, write_timeout: SECONDS, max_retries: 0) do |http|
        http.post(VERIFY.path, URI.encode_www_form(secret: self.class.keys[:secret_key], response: answer), "Content-Type" => "application/x-www-form-urlencoded")
      end
      result = JSON.parse(reply.body)
      result = {} unless result.is_a?(Hash)
      # Whoever runs the app has to know when a key is wrong.
      codes = Array(result["error-codes"]).grep(/secret/)
      Rails.logger.error("[forms] Turnstile refused our key: #{codes.join(", ")}") if codes.any?
      result
    rescue JSON::ParserError, SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
      Rails.logger.warn("[forms] no answer from Turnstile: #{e.class}")
      {}
    end
  end
end
