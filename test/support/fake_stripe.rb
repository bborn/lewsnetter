require "puma"
require "puma/server"
require "rack"

# A small Stripe that runs on this machine, so the real stripe gem makes real
# HTTP calls in tests without ever leaving 127.0.0.1. It knows subscriptions
# and Checkout Sessions, single payments with their refunds and disputes, and
# records every request.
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

  attr_reader :requests, :subscriptions, :sessions, :payments, :refunds
  # Set to a Rack response to make every matching request fail.
  attr_accessor :failure
  # {only: /DELETE/, seconds: 1} does the work, then keeps the answer back.
  attr_accessor :slow
  # {only: /GET/, run: -> {}} runs once, after the answer is made and before it
  # is sent.
  attr_accessor :meanwhile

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
    @payments = {}
    @refunds = []
    @replays = {}
    @lock = Mutex.new
  end

  # Somebody pays for an open checkout. Returns the payment's id.
  def pay(session_id)
    session = sessions.fetch(session_id)
    raise "#{session_id} is #{session[:status]}" unless session[:status] == "open"

    id = "pi_#{payments.size + 1}"
    payments[id] = {id:, object: "payment_intent", metadata: session[:metadata],
                    latest_charge: {id: "ch_#{id}", object: "charge", payment_intent: id, amount: session[:amount_total], amount_refunded: 0, disputed: false}, disputes: []}
    session.merge!(status: "complete", payment_status: "paid", payment_intent: id, url: nil)
    id
  end

  def refund(payment_id, cents = nil)
    charge = payments.fetch(payment_id)[:latest_charge]
    charge[:amount_refunded] = cents ? charge[:amount_refunded] + cents : charge[:amount]
  end

  # Opens a dispute, or changes the one with this number.
  def dispute(payment_id, status, number: 1, amount: nil, currency: "usd")
    payment = payments.fetch(payment_id)
    payment[:latest_charge][:disputed] = true
    id = "dp_#{payment_id}_#{number}"
    payment[:disputes].reject! { |dispute| dispute[:id] == id }
    payment[:disputes] << {id:, object: "dispute", payment_intent: payment_id, status:, currency:, amount: amount || payment[:latest_charge][:amount]}
  end

  def add_subscription(id, status: "active", customer: "cus_1", **attributes)
    subscriptions[id] = {id:, object: "subscription", status:, customer:, **attributes}
  end

  def add_session(id, client_reference_id:, status: "open", subscription: nil)
    sessions[id] = {id:, object: "checkout.session", status:, subscription:,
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
    key = env["HTTP_IDEMPOTENCY_KEY"]
    requests << {line:, params: request.params, idempotency_key: key}
    once(key, request.params) do
      answer(line, request).tap do
        sleep slow[:seconds] if slow && line.match?(slow[:only])
        if meanwhile && line.match?(meanwhile[:only])
          run, self.meanwhile = meanwhile[:run], nil
          run.call
        end
      end
    end
  end

  private

  # The same key gets the first answer again, for a day, but only with the same
  # parameters and once the first request is done.
  def once(key, params)
    return yield if key.nil?

    first = @lock.synchronize { @replays[key] || (@replays[key] = {params:}) && nil }
    if first
      return error(400, type: "idempotency_error", message: "Keys for idempotent requests can only be used with the same parameters") if first[:params] != params
      return first[:answer] || error(409, type: "invalid_request_error", code: "idempotency_key_in_use", message: "There is currently another in-progress request using this key")
    end
    yield.tap { |answer| @replays[key][:answer] = answer }
  end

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
      raise RealNetworkCall, "a test listed every checkout on the Stripe account"
    when %r{\AGET /v1/checkout/sessions/(\w+)\z}
      return missing("checkout.session", $1) unless sessions[$1]
      session = sessions[$1]
      session = session.merge(payment_intent: payments[session[:payment_intent]].except(:disputes)) if session[:payment_intent] && request.params["expand"]
      json(session)
    when "POST /v1/checkout/sessions"
      id = "cs_#{sessions.size + 1}"
      add_session(id, client_reference_id: request.params["client_reference_id"])
      url = "https://checkout.example.test/#{id}"
      if request.params["mode"] == "payment"
        price = request.params.dig("line_items", 0, "price_data") || request.params.dig("line_items", "0", "price_data")
        sessions[id].merge!(mode: "payment", payment_status: "unpaid", amount_total: price["unit_amount"].to_i, currency: price["currency"],
          metadata: request.params["metadata"], payment_intent: nil, url:)
      end
      json(sessions[id].merge(url:))
    when %r{\APOST /v1/checkout/sessions/(\w+)/expire\z}
      session = sessions[$1]
      return error(400, type: "invalid_request_error", message: "Only open sessions can be expired.") unless session[:status] == "open"
      session[:status] = "expired"
      json(session)
    when "GET /v1/disputes"
      list(payments.fetch(request.params["payment_intent"])[:disputes], request)
    when "POST /v1/refunds"
      id = request.params["payment_intent"]
      refunds << id
      refund(id)
      json(id: "re_#{refunds.size}", object: "refund", payment_intent: id, status: "succeeded")
    else
      raise "FakeStripe doesn't know #{line}"
    end
  end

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
