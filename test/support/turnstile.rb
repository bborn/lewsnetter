# Cloudflare Turnstile that answers what the test says, so no test asks the
# real one. `@asked` holds what we sent it. The keys are Cloudflare's published
# test keys, or made up when a test needs the full comparison.
module Turnstile
  extend ActiveSupport::Concern

  KEYS = {"TURNSTILE_SITE_KEY" => "1x00000000000000000000BB", "TURNSTILE_SECRET_KEY" => "1x0000000000000000000000000000000AA"}.freeze
  OWN_KEYS = {"TURNSTILE_SITE_KEY" => "own-site-key", "TURNSTILE_SECRET_KEY" => "own-secret"}.freeze

  included do
    setup do
      @asked = []
      @original_start = Net::HTTP.method(:start)
    end
    teardown do
      KEYS.each_key { ENV.delete(it) }
      Net::HTTP.define_singleton_method(:start, @original_start)
    end
  end

  # Without a block nobody answers.
  def turnstile(keys = OWN_KEYS, &answer)
    ENV.update(keys)
    asked = @asked
    original = @original_start
    Net::HTTP.define_singleton_method(:start) do |host, *rest, **options, &block|
      next original.call(host, *rest, **options, &block) unless host == "challenges.cloudflare.com"
      raise Net::OpenTimeout unless answer

      http = Object.new
      http.define_singleton_method(:post) do |_path, body, _headers|
        asked << URI.decode_www_form(body).to_h
        reply = answer.call
        Struct.new(:body).new(reply.is_a?(String) ? reply : reply.to_json)
      end
      block.call(http)
    end
  end
end
