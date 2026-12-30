require "test_helper"
require "support/billing_test_helper"

class Webhooks::Incoming::StripeWebhooksControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include BillingTestHelper

  SECRET = "whsec_test_secret"

  setup do
    @previous_secret = ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"]
    ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"] = SECRET
    @payload = {id: "evt_test", object: "event", type: "customer.updated", data: {object: {}}}.to_json
  end

  teardown do
    ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"] = @previous_secret
  end

  test "a payload signed with another secret is rejected with 400 and not stored" do
    assert_no_difference -> { Webhooks::Incoming::StripeWebhook.count } do
      post_webhook(@payload, signature_for(@payload, "whsec_some_other_endpoint"))
    end
    assert_response :bad_request
  end

  test "a request without a signature is rejected with 400" do
    assert_no_difference -> { Webhooks::Incoming::StripeWebhook.count } do
      post_webhook(@payload, nil)
    end
    assert_response :bad_request
  end

  # What the app knows decides, not the type. The second value is what Stripe
  # has, if the message alone doesn't tell.
  test "a message about us is stored" do
    team = create(:team, stripe_customer_id: "cus_ours")
    linked = create_stripe_subscription(team, status: "active", stripe_subscription_id: "sub_ours")
    opened = create_stripe_subscription(create(:team))
    opened.remember_checkout_session("cs_ours")
    AI::Purchase.create!(team: team, price_cents: 500, currency: "usd", ai_micros: 4_000_000, checkout_session_id: "cs_pack", payment_intent_id: "pi_pack")
    checkout = {object: "checkout.session", mode: "subscription", subscription: "sub_new", client_reference_id: "999999"}

    [
      # A new customer, before anything of theirs is saved.
      ["checkout.session.completed", {id: "cs_ours", object: "checkout.session", mode: "subscription", subscription: "sub_new", client_reference_id: opened.id.to_s}],
      ["checkout.session.completed", {id: "cs_ours", object: "checkout.session", mode: "subscription", subscription: "sub_new", client_reference_id: opened.id.to_s}, stripe_subscription("sub_new", price: "price_other")],
      ["checkout.session.completed", {id: "cs_new", **checkout}, stripe_subscription("sub_new")],
      ["checkout.session.completed", {id: "cs_new", **checkout}, stripe_subscription("sub_new", price: "price_retired")],
      ["customer.subscription.created", stripe_subscription("sub_new", status: "incomplete").to_hash],
      ["customer.subscription.updated", stripe_subscription("sub_new").to_hash],
      ["customer.subscription.deleted", stripe_subscription("sub_new", status: "canceled", price: "price_retired").to_hash],
      ["checkout.session.completed", {id: "cs_new", object: "checkout.session", mode: "payment", metadata: {ai_purchase: "7"}}],
      ["charge.refunded", {id: "ch_new", object: "charge", payment_intent: "pi_new", metadata: {ai_purchase: "7"}}],
      ["charge.dispute.created", {object: "dispute", charge: "ch_new", payment_intent: "pi_new"}, charge("ch_new", metadata: {ai_purchase: "7"})],
      # One we know, whatever they pay.
      ["checkout.session.completed", {id: "cs_new", customer: "cus_ours", **checkout}, stripe_subscription("sub_new", price: "price_other")],
      ["customer.subscription.updated", stripe_subscription("sub_ours", price: "price_other").to_hash],
      ["customer.subscription.created", stripe_subscription("sub_new", price: "price_other").to_hash.merge(customer: "cus_ours")],
      ["customer.updated", {id: "cus_ours", object: "customer"}],
      ["invoice.payment_failed", {object: "invoice", parent: {subscription_details: {subscription: "sub_ours"}}}],
      ["checkout.session.completed", {id: "cs_pack", object: "checkout.session", mode: "payment"}],
      ["charge.refunded", {object: "charge", payment_intent: "pi_pack"}],
      ["charge.refund.updated", {object: "refund", charge: "ch_1", payment_intent: "pi_pack"}],
      ["charge.dispute.closed", {object: "dispute", charge: "ch_1", payment_intent: "pi_1"}, charge("ch_1", customer: "cus_ours")],
      # Nobody can tell, because Stripe doesn't answer.
      ["checkout.session.completed", {id: "cs_new", **checkout}],
      ["charge.refund.updated", {object: "refund", charge: "ch_1", payment_intent: "pi_1"}],
      ["charge.dispute.created", {object: "dispute", payment_intent: "pi_1"}]
    ].each do |type, object, at_stripe|
      stub_stripe(*[at_stripe].compact)
      assert_stored(1, type, object)
      assert_response :created
    end
    assert_equal "sub_ours", linked.reload.stripe_subscription_id
  end

  test "a message about another product on the Stripe account is answered and forgotten" do
    create_stripe_subscription(create(:team, stripe_customer_id: "cus_ours"), status: "active", stripe_subscription_id: "sub_ours")
    theirs = create_stripe_subscription(create(:team))
    checkout = {id: "cs_other", object: "checkout.session", customer: "cus_other"}
    log = StringIO.new

    logging_to(log) do
      [
        ["checkout.session.completed", {**checkout, mode: "subscription", subscription: "sub_other"}],
        ["checkout.session.completed", {**checkout, mode: "subscription", subscription: "sub_other", client_reference_id: "user-7"}],
        # The same number as a record here.
        ["checkout.session.completed", {**checkout, mode: "subscription", subscription: "sub_other", client_reference_id: theirs.id.to_s}, stripe_subscription("sub_other", price: "price_other")],
        ["checkout.session.completed", {**checkout, mode: "payment", client_reference_id: theirs.id.to_s, metadata: {order: "7"}}],
        ["customer.subscription.created", stripe_subscription("sub_other", price: "price_other").to_hash],
        ["customer.subscription.updated", stripe_subscription("sub_other", price: "price_other").to_hash],
        ["customer.subscription.deleted", stripe_subscription("sub_other", price: "price_other").to_hash],
        ["charge.refunded", {object: "charge", customer: "cus_other", payment_intent: "pi_other"}],
        ["charge.refund.updated", {object: "refund", charge: "ch_other", payment_intent: "pi_other"}, charge("ch_other", customer: "cus_other")],
        ["charge.dispute.created", {object: "dispute", charge: "ch_other", payment_intent: "pi_other"}, charge("ch_other")],
        ["customer.updated", {id: "cus_other", object: "customer"}],
        ["invoice.payment_failed", {object: "invoice", customer: "cus_other"}]
      ].each do |type, object, at_stripe|
        stub_stripe(*[at_stripe].compact)
        assert_stored(0, type, object.merge(customer_email: "private@acme.example"))
        assert_response :ok
        assert_includes log.string, "[stripe] skipped #{type} evt_test: not about us"
      end
    end
    assert_not_includes log.string, "private"
    assert_nil theirs.reload.stripe_subscription_id
  end

  # It may be a customer of ours whose plan is missing from products.yml.
  test "a skipped checkout with the id of a record here is reported, without the person" do
    record = create_stripe_subscription(create(:team))
    checkout = {id: "cs_other", object: "checkout.session", mode: "subscription", subscription: "sub_other", customer_details: {name: "private name", email: "private@acme.example"}}
    stub_stripe(stripe_subscription("sub_other", price: "price_other"))
    {
      {client_reference_id: record.id.to_s} => "ERROR",
      {client_reference_id: "999999"} => "WARN",
      {client_reference_id: record.id.to_s, mode: "payment", subscription: nil} => "WARN",
      {client_reference_id: "user-7"} => "INFO"
    }.each do |attributes, level|
      log = StringIO.new
      reports = sentry_messages { logging_to(log) { assert_stored(0, "checkout.session.completed", {**checkout, **attributes}) } }
      assert_response :ok
      assert_match(/^#{level} .*skipped checkout.session.completed evt_test/, log.string)
      assert_not_includes log.string + reports.inspect, "private"
      next assert_empty reports unless level == "ERROR"

      assert_equal [{level: :error, extra: {type: "checkout.session.completed", event: "evt_test", price: "price_other"}}], reports.map(&:last)
      assert_includes log.string, "price_other"
    end
  end

  test "the log says which message came, and nothing about the person" do
    create(:team, stripe_customer_id: "cus_ours")
    log = StringIO.new
    person = {name: "private name", email: "private@acme.example", phone: "private phone", address: {line1: "private street"}}
    charge = {object: "charge", payment_intent: "pi_1", billing_details: person, receipt_url: "https://private.example",
              payment_method_details: {card: {last4: "private 4242", fingerprint: "private print"}}}
    {
      "charge.refunded" => charge,
      "charge.dispute.created" => {object: "dispute", payment_intent: "pi_1", evidence: {customer_purchase_ip: "private ip", customer_name: "private name"}},
      "checkout.session.completed" => {object: "checkout.session", mode: "subscription", customer_details: person}
    }.each_with_index do |(type, object), number|
      log.truncate(0)
      payload = {id: "evt_#{number}", object: "event", type:, data: {object: {customer: "cus_ours", **object}, previous_attributes: {name: "private old name"}}}.to_json
      logging_to(log) { post_webhook(payload, signature_for(payload, SECRET)) }
      assert_response :created
      assert_includes log.string, type
      assert_includes log.string, "evt_#{number}"
      assert_not_includes log.string, "private", type
    end
  end

  test "webhooks require a configured signing secret" do
    [nil, ""].each do |secret|
      ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"] = secret
      assert_no_difference -> { Webhooks::Incoming::StripeWebhook.count } do
        post_webhook(@payload, signature_for(@payload, SECRET))
      end
      assert_response :bad_request
    end
  end

  test "webhooks take a subscription from checkout to canceled" do
    subscription, session = first_checkout

    complete_checkout(session)
    assert_first_checkout_done subscription, session

    stub_stripe # Stripe doesn't answer any more, so the events have to do.
    deliver_subscription(session.subscription, status: "past_due")
    assert_status "overdue", subscription

    deliver_subscription(session.subscription, status: "active", cancel_at_period_end: true)
    assert_status "canceling", subscription

    deliver("customer.subscription.deleted", id: session.subscription, object: "subscription", status: "canceled")
    assert_status "canceled", subscription
  end

  test "a checkout is finished even when its subscription events came first" do
    subscription, session = first_checkout

    assert_job_raises(Billing::ChecksUnknownSubscriptions::UnknownSubscription) do
      deliver_subscription(session.subscription, status: "active")
    end
    complete_checkout(session)

    assert_first_checkout_done subscription, session
  end

  test "a subscription that ended before its checkout was linked still shows as canceled" do
    subscription, session = first_checkout(status: "canceled")

    deliver("customer.subscription.deleted", **subscription_object(session.subscription, status: "canceled"))
    assert_status "initiated", subscription

    complete_checkout(session)
    assert_status "canceled", subscription
  end

  test "a checkout that needs no payment follows Stripe's status" do
    subscription, session = first_checkout(payment_status: "no_payment_required", status: "trialing")

    complete_checkout(session)

    assert_status "trialing", subscription
  end

  test "an unpaid checkout is linked and waits for its subscription events" do
    subscription, session = first_checkout(payment_status: "unpaid")

    complete_checkout(session)
    assert_status "initiated", subscription

    deliver_subscription(session.subscription, status: "active")
    assert_status "active", subscription
  end

  test "a canceled subscription stays canceled when events arrive late" do
    subscription = create_stripe_subscription(create(:team), status: "active", stripe_subscription_id: "sub_1")

    [{status: "canceled", cancel_at_period_end: true}, {status: "active"}, {status: "active", cancel_at_period_end: true}].each do |attributes|
      deliver_subscription("sub_1", **attributes)
      assert_status "canceled", subscription
    end
  end

  test "a first checkout works when the webhooks arrive before the customer returns" do
    subscription, session = first_checkout

    complete_checkout(session)
    deliver_subscription(session.subscription, status: "active")
    assert_equal :unchanged, Billing::Stripe::Subscription.find(subscription.id).refresh_from_checkout_session(session)

    assert_first_checkout_done subscription, session
  end

  test "a first checkout works when the customer returns before the webhooks arrive" do
    subscription, session = first_checkout

    assert_equal :updated, subscription.refresh_from_checkout_session(session)
    deliver("customer.subscription.created", **subscription_object(session.subscription, status: "incomplete"))
    deliver_subscription(session.subscription, status: "active")
    complete_checkout(session)

    assert_first_checkout_done subscription, session
  end

  test "a subscription at a retired price keeps following Stripe" do
    subscription = create_stripe_subscription(create(:team), stripe_subscription_id: "sub_1")

    {"active" => "active", "past_due" => "overdue", "trialing" => "trialing", "canceled" => "canceled"}.each do |stripe_status, expected|
      deliver_subscription("sub_1", status: stripe_status, price: "price_retired")
      assert_status expected, subscription
    end
    assert_equal ["pro_monthly_2026"], subscription.generic_subscription.included_prices.pluck(:price_id)
  end

  test "only catalog prices start a subscription" do
    subscription = create_stripe_subscription(create(:team), stripe_subscription_id: "sub_1")

    %w[active trialing past_due unpaid incomplete paused].product([true, false]).each do |status, cancel_at_period_end|
      assert_unknown_price { deliver_subscription("sub_1", status: status, cancel_at_period_end: cancel_at_period_end, price: "price_other") }
      assert_status "initiated", subscription
    end
    assert_unknown_price { deliver_subscription("sub_1", status: "active", items: {data: []}) }
    assert_status "initiated", subscription
    assert_empty subscription.generic_subscription.included_prices
  end

  test "a checkout is only linked when its price is in the catalog" do
    %w[paid unpaid].each do |payment_status|
      subscription, session = first_checkout(payment_status: payment_status, price: "price_other")
      subscription.update_column(:updated_at, 1.hour.ago)

      assert_changes(-> { subscription.reload.updated_at.to_i }) do
        assert_unknown_price { complete_checkout(session) }
      end
      assert_nil subscription.reload.stripe_subscription_id
      assert_nil subscription.team.stripe_customer_id
      assert_status "initiated", subscription

      next_session = checkout_session_for(subscription, id: "cs_next", subscription: "sub_next_#{subscription.id}")
      stub_stripe(stripe_subscription(next_session.subscription))
      complete_checkout(next_session)
      assert_first_checkout_done subscription, next_session
    end
  end

  test "a checkout stays linked when Stripe can't be reached" do
    subscription, session = first_checkout
    replace_singleton_method(Stripe::Subscription, :retrieve) { |_id| raise Stripe::APIConnectionError, "timed out" }

    assert_job_raises(Stripe::APIConnectionError) { complete_checkout(session) }
    assert_equal session.subscription, subscription.reload.stripe_subscription_id
    assert_status "initiated", subscription

    deliver_subscription(session.subscription, status: "active")
    assert_status "active", subscription
  end

  test "a checkout this record didn't open isn't linked when Stripe can't be reached" do
    subscription, session = first_checkout
    replace_singleton_method(Stripe::Subscription, :retrieve) { |_id| raise Stripe::APIConnectionError, "timed out" }

    assert_job_raises(Stripe::APIConnectionError) { complete_checkout(checkout_session_for(subscription, id: "cs_other", subscription: "sub_other")) }
    assert_nil subscription.reload.stripe_subscription_id

    stub_stripe(stripe_subscription(session.subscription))
    complete_checkout(session)
    assert_first_checkout_done subscription, session
  end

  test "a running subscription still winds down at a price outside the catalog" do
    {
      {status: "past_due"} => "overdue",
      {status: "active", cancel_at_period_end: true} => "canceling",
      {status: "canceled"} => "canceled",
      {status: "active"} => "active",
      {status: "paused"} => nil
    }.each do |attributes, expected|
      subscription = create_stripe_subscription(create(:team), status: "active", stripe_subscription_id: "sub_#{SecureRandom.hex(4)}")
      deliver_subscription(subscription.stripe_subscription_id, price: "price_other", **attributes)
      assert_status expected, subscription
    end
  end

  test "canceled in Stripe's customer portal, then resumed, then ended" do
    subscription = create_stripe_subscription(create(:team), status: "active", stripe_subscription_id: "sub_1")
    month_end = 1.month.from_now.to_i
    # Also when only the event says so, because Stripe doesn't answer.
    [true, false].each do |answers|
      {{cancel_at: month_end} => "canceling", {cancel_at: nil} => "active", {status: "past_due", cancel_at: month_end} => "overdue"}.each do |attributes, expected|
        stub_stripe(*([stripe_subscription("sub_1", **attributes)] if answers))
        deliver_subscription("sub_1", **attributes)
        assert_status expected, subscription
      end
    end
    # What the hourly CardDeclinedJob asks.
    stub_stripe(stripe_subscription("sub_1", cancel_at: month_end))
    subscription.refresh_status
    assert_status "canceling", subscription
    deliver("customer.subscription.deleted", id: "sub_1", object: "subscription", status: "canceled")
    assert_status "canceled", subscription
  end

  test "a late event doesn't undo what Stripe says now" do
    {"past_due" => "active", "incomplete" => "active", "active" => "past_due"}.each do |late, now|
      subscription = create_stripe_subscription(create(:team), status: "active", stripe_subscription_id: "sub_#{SecureRandom.hex(4)}")
      stub_stripe(stripe_subscription(subscription.stripe_subscription_id, status: now))
      deliver_subscription(subscription.stripe_subscription_id, status: late)
      assert_status((now == "past_due") ? "overdue" : now, subscription)
    end
  end

  test "a running subscription doesn't go back to waiting for its first payment" do
    %w[trialing active canceling overdue].each do |status|
      subscription = create_stripe_subscription(create(:team), status: status, stripe_subscription_id: "sub_#{SecureRandom.hex(4)}")
      deliver_subscription(subscription.stripe_subscription_id, status: "incomplete")
      assert_status status, subscription
    end
  end

  test "canceling while the card is declined doesn't restart its 14 days" do
    freeze_time
    subscription = create_stripe_subscription(create(:team), status: "overdue", stripe_subscription_id: "sub_1")
    since = Time.current
    travel 5.days
    [true, false].each do |cancel|
      deliver_subscription("sub_1", status: "past_due", cancel_at_period_end: cancel)
      assert_status "overdue", subscription
      assert_equal since, subscription.generic_subscription.reload.overdue_since
    end
    deliver_subscription("sub_1", status: "active", cancel_at_period_end: true)
    assert_status "canceling", subscription
  end

  test "a card that works again counts at a price outside the catalog too" do
    subscription = create_stripe_subscription(create(:team), status: "overdue", stripe_subscription_id: "sub_1")
    deliver_subscription("sub_1", status: "active", price: "price_other")
    assert_status "active", subscription
  end

  test "a completed checkout is linked to the subscription it was opened for" do
    subscription = create_stripe_subscription(create(:team, stripe_customer_id: "cus_team"))
    stub_stripe(stripe_subscription("sub_1"), stripe_subscription("sub_2"))
    session = ->(**attributes) { checkout_session_for(subscription, customer: "cus_team", subscription: "sub_1", **attributes) }

    [
      {customer: "cus_other"},
      {mode: "payment"},
      {payment_link: "plink_1"},
      {subscription: nil},
      {client_reference_id: "#{subscription.id}-other"},
      {client_reference_id: nil}
    ].each do |attributes|
      complete_checkout(session.call(**attributes))
      assert_nil subscription.reload.stripe_subscription_id, attributes.inspect
    end

    complete_checkout(session.call)
    assert_equal "sub_1", subscription.reload.stripe_subscription_id

    complete_checkout(session.call(subscription: "sub_2"))
    assert_equal "sub_1", subscription.reload.stripe_subscription_id
  end

  private

  def assert_stored(number, type, object)
    payload = {id: "evt_test", object: "event", type: type, data: {object: object}}.to_json
    adapter, ActiveJob::Base.queue_adapter = ActiveJob::Base.queue_adapter, :test
    assert_enqueued_jobs(number) do
      assert_difference(-> { Webhooks::Incoming::StripeWebhook.count }, number, payload) do
        post_webhook(payload, signature_for(payload, SECRET))
      end
    end
  ensure
    ActiveJob::Base.queue_adapter = adapter
  end

  def charge(id, **attributes) = Stripe::Charge.construct_from(id: id, object: "charge", customer: nil, metadata: {}, **attributes)

  def logging_to(log)
    before = [Rails.logger, ActionController::Base.logger]
    Rails.logger = ActionController::Base.logger = ActiveSupport::Logger.new(log, formatter: ->(level, _, _, message) { "#{level} #{message}\n" })
    yield
  ensure
    Rails.logger, ActionController::Base.logger = before
  end

  def sentry_messages
    messages = []
    replace_singleton_method(Sentry, :capture_message) { |message, **details| messages << [message, details] }
    yield
    messages
  end

  def first_checkout(payment_status: "paid", **stripe_attributes)
    subscription = create_stripe_subscription(create(:team))
    subscription.generic_subscription.included_prices.create!(price_id: "pro_monthly_2027", quantity: 1)
    session = checkout_session_for(subscription, payment_status: payment_status)
    subscription.remember_checkout_session(session.id)
    stub_stripe(session, stripe_subscription(session.subscription, **stripe_attributes))
    [subscription, session]
  end

  def assert_first_checkout_done(subscription, session)
    assert_status "active", subscription
    assert_equal session.subscription, subscription.reload.stripe_subscription_id
    assert_equal session.customer, subscription.team.stripe_customer_id
    assert_equal ["pro_monthly_2027"], subscription.generic_subscription.included_prices.pluck(:price_id)
  end

  def assert_status(expected, subscription)
    status = subscription.generic_subscription.reload.status
    expected.nil? ? assert_nil(status) : assert_equal(expected, status)
  end

  def assert_unknown_price(&block)
    assert_job_raises(Billing::ProcessesStripeWebhook::UnknownPrice, &block)
  end

  # perform_enqueued_jobs wraps what the job raised.
  def assert_job_raises(error_class, &block)
    assert_kind_of error_class, assert_raises(Minitest::UnexpectedError, &block).error
  end

  def complete_checkout(session)
    deliver("checkout.session.completed", **session.to_hash)
  end

  def deliver_subscription(id, **attributes)
    deliver("customer.subscription.updated", **subscription_object(id, **attributes))
  end

  def subscription_object(id, items: nil, **attributes)
    stripe_subscription(id, **attributes).to_hash.merge({items: items}.compact)
  end

  def deliver(type, **object)
    payload = {id: "evt_#{SecureRandom.hex(4)}", object: "event", type: type, data: {object: object}}.to_json
    perform_enqueued_jobs { post_webhook(payload, signature_for(payload, SECRET)) }
    assert_response :created
  end

  def signature_for(payload, secret)
    timestamp = Time.now
    signature = Stripe::Webhook::Signature.compute_signature(timestamp, payload, secret)
    Stripe::Webhook::Signature.generate_header(timestamp, signature)
  end

  def post_webhook(payload, signature)
    headers = {"CONTENT_TYPE" => "application/json"}
    headers["HTTP_STRIPE_SIGNATURE"] = signature if signature
    post "/webhooks/incoming/stripe_webhooks", params: payload, headers: headers
  end
end
