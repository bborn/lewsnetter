require "puma"
require "puma/server"
require "rack"

# A small Stripe that runs on this machine, so the real stripe gem makes real
# HTTP calls in tests without ever leaving 127.0.0.1. It knows subscriptions
# and Checkout Sessions, and records every request.
class FakeStripe
  # Not a StandardError, so no rescue in the app can hide it.
  class RealNetworkCall < Exception; end # rubocop:disable Lint/InheritException

  # Any Stripe call that is not aimed at a FakeStripe fails the test.
  module BlockRealStripe
    def connect
      if address.to_s.end_with?("stripe.com")
        raise RealNetworkCall, "a test tried to reach #{address}; use FakeStripe.run"
      end
      super
    end
  end

  attr_reader :requests, :subscriptions, :sessions
  # Set to a Rack response to make every matching request fail.
  attr_accessor :failure
  # {only: /DELETE/, seconds: 1} does the work, then keeps the answer back.
  attr_accessor :slow

  # Points the stripe gem at a fresh fake for the block.
  def self.run
    fake = new
    config = Stripe.config
    before = {api_key: Stripe.api_key, api_base: config.api_base, max_network_retries: config.max_network_retries}
    server = Puma::Server.new(fake, nil, {min_threads: 0, max_threads: 5, log_writer: Puma::LogWriter.null})
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    Stripe.api_key = "sk_test_fake"
    Stripe.api_base = "http://127.0.0.1:#{port}"
    Stripe.max_network_retries = 0
    yield fake
  ensure
    before&.each { |name, value| Stripe.public_send(:"#{name}=", value) }
    server&.stop(true)
  end

  def initialize
    @requests = []
    @subscriptions = {}
    @sessions = {}
  end

  def add_subscription(id, status: "active", customer: "cus_1", **attributes)
    subscriptions[id] = {id:, object: "subscription", status:, customer:, **attributes}
  end

  def add_session(id, client_reference_id:, success_url:, status: "open", subscription: nil, created: Time.now.to_i)
    sessions[id] = {id:, object: "checkout.session", status:, subscription:, created:, success_url:,
                    client_reference_id: client_reference_id.to_s}
  end

  def fail_with(status, type:, message:, code: nil, only: //)
    self.failure = {only:, response: error(status, type:, message:, code:)}
  end

  def paths = requests.map { |request| request[:line] }

  def cancelled = paths.grep(/\ADELETE/).map { |line| line.split("/").last }

  def call(env)
    request = Rack::Request.new(env)
    line = "#{request.request_method} #{request.path}"
    requests << {line:, params: request.params, idempotency_key: env["HTTP_IDEMPOTENCY_KEY"]}
    answer(line, request).tap { sleep slow[:seconds] if slow && line.match?(slow[:only]) }
  end

  private

  def answer(line, request)
    return failure[:response] if failure && line.match?(failure[:only])

    case line
    when "GET /v1/subscriptions"
      # Stripe leaves canceled ones out unless asked for them.
      list(subscriptions.values.select { |s| s[:customer] == request.params["customer"] && s[:status] != "canceled" }, request)
    when %r{\AGET /v1/subscriptions/(\w+)\z}
      subscriptions[$1] ? json(subscriptions[$1]) : missing("subscription", $1)
    when %r{\ADELETE /v1/subscriptions/(\w+)\z}
      subscription = subscriptions[$1]
      return missing("subscription", $1) if subscription.nil? || subscription[:status] == "canceled"
      subscription[:status] = (subscription[:status] == "incomplete") ? "incomplete_expired" : "canceled"
      json(subscription)
    when "GET /v1/checkout/sessions"
      since = request.params.dig("created", "gte").to_i
      list(sessions.values.select { |s| s[:created] >= since }, request)
    when %r{\AGET /v1/checkout/sessions/(\w+)\z}
      sessions[$1] ? json(sessions[$1]) : missing("checkout.session", $1)
    when "POST /v1/checkout/sessions"
      # The same key gets the first answer again, for a day.
      id = replays[requests.last[:idempotency_key]] ||= "cs_#{sessions.size + 1}"
      sessions[id] || add_session(id, **request.params.slice("client_reference_id", "success_url").symbolize_keys)
      json(sessions[id].merge(url: "https://checkout.example.test/#{id}"))
    when %r{\APOST /v1/checkout/sessions/(\w+)/expire\z}
      session = sessions[$1]
      return error(400, type: "invalid_request_error", message: "Only open sessions can be expired.") unless session[:status] == "open"
      session[:status] = "expired"
      json(session)
    else
      raise "FakeStripe doesn't know #{line}"
    end
  end

  def replays = @replays ||= {}

  # Newest first, a page at a time, like Stripe.
  def list(items, request)
    items = items.reverse
    after = request.params["starting_after"]
    items = items.drop(items.index { |item| item[:id] == after } + 1) if after
    limit = (request.params["limit"] || 10).to_i
    json(object: "list", url: request.path, data: items.first(limit), has_more: items.size > limit)
  end

  def missing(kind, id) = error(404, type: "invalid_request_error", code: "resource_missing", message: "No such #{kind}: '#{id}'")

  def error(status, **details) = [status, {"content-type" => "application/json"}, [{error: details}.to_json]]

  def json(body) = [200, {"content-type" => "application/json"}, [body.to_json]]
end

Net::HTTP.prepend(FakeStripe::BlockRealStripe)
