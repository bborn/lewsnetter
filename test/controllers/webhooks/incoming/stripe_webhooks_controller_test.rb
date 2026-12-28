require "test_helper"

class Webhooks::Incoming::StripeWebhooksControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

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

  test "a correctly signed payload is stored" do
    assert_difference -> { Webhooks::Incoming::StripeWebhook.count }, 1 do
      post_webhook(@payload, signature_for(@payload, SECRET))
    end
    assert_response :created
  end

  test "webhooks require a configured signing secret" do
    [nil, ""].each do |secret|
      ENV["STRIPE_WEBHOOKS_ENDPOINT_SECRET"] = secret
      assert_no_difference -> { Webhooks::Incoming::StripeWebhook.count } do
        post_webhook(@payload, signature_for(@payload, ""))
      end
      assert_response :bad_request
    end
  end

  test "webhooks take a subscription from checkout to canceled" do
    team = create(:team)
    subscription = create(:billing_stripe_subscription, team: team, stripe_subscription_id: nil)
    generic = create(:billing_subscription, team: team, provider_subscription: subscription, status: "initiated")

    deliver("checkout.session.completed", id: "cs_1", client_reference_id: subscription.id.to_s, subscription: "sub_1")
    assert_equal "sub_1", subscription.reload.stripe_subscription_id

    deliver("customer.subscription.updated", id: "sub_1", status: "active", items: {data: []})
    assert_equal "active", generic.reload.status

    deliver("customer.subscription.updated", id: "sub_1", status: "active", cancel_at_period_end: true, items: {data: []})
    assert_equal "canceling", generic.reload.status

    deliver("customer.subscription.deleted", id: "sub_1", status: "canceled")
    assert_equal "canceled", generic.reload.status
  end

  private

  def deliver(type, object)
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
