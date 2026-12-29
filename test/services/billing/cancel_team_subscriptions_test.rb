require "test_helper"

class Billing::CancelTeamSubscriptionsTest < ActiveSupport::TestCase
  MESSAGE = "We couldn't cancel this team's subscription, so nothing was deleted. Please try again in a few minutes."
  PERMANENT = "We couldn't cancel this team's subscription, so nothing was deleted. Please contact support, because trying again won't help."

  setup { @team = create(:team) }
  teardown { Stripe::Instrumentation.unsubscribe(:request_begin, :while_cancelling) }

  # Every status Stripe has that isn't over yet, with what our row says. Paused
  # has no local status, so the webhook saves nil.
  {
    "active" => "active", "trialing" => "trialing", "past_due" => "overdue",
    "unpaid" => "overdue", "incomplete" => "pending", "paused" => nil
  }.each do |stripe_status, local_status|
    test "cancels a subscription that is #{stripe_status}" do
      with_stripe do |stripe|
        subscribe("sub_1", status: local_status)
        stripe.add_subscription("sub_1", status: stripe_status)

        assert @team.destroy
        assert_equal ["sub_1"], stripe.cancelled
        assert_team_gone
      end
    end
  end

  test "cancels right away a subscription set to cancel at period end" do
    with_stripe do |stripe|
      subscribe("sub_1", status: "canceling")
      stripe.add_subscription("sub_1", cancel_at_period_end: true)

      assert @team.destroy
      assert_equal ["sub_1"], stripe.cancelled
    end
  end

  test "asks Stripe even when our row says canceled" do
    with_stripe do |stripe|
      subscribe("sub_1", status: "canceled")
      stripe.add_subscription("sub_1", status: "active")

      assert @team.destroy
      assert_equal ["sub_1"], stripe.cancelled
    end
  end

  test "gives no refund and makes no last invoice" do
    with_stripe do |stripe|
      subscribe("sub_1")
      stripe.add_subscription("sub_1")
      @team.destroy

      request = stripe.requests.find { |r| r[:line].start_with?("DELETE") }
      assert_equal({"prorate" => "false", "invoice_now" => "false"}, request[:params])
    end
  end

  test "cancels every subscription on the team" do
    with_stripe do |stripe|
      %w[sub_1 sub_2].each do |id|
        subscribe(id)
        stripe.add_subscription(id)
      end

      assert @team.destroy
      assert_equal %w[sub_1 sub_2], stripe.cancelled.sort
    end
  end

  test "cancels subscriptions on the team's Stripe customer that we have no row for" do
    @team.update!(stripe_customer_id: "cus_1")
    with_stripe do |stripe|
      ids = (1..101).map { |n| "sub_#{n}" } # more than one page
      ids.each { |id| stripe.add_subscription(id, customer: "cus_1") }
      stripe.add_subscription("sub_other", customer: "cus_other")

      assert @team.destroy
      assert_equal ids.sort, stripe.cancelled.sort
    end
  end

  test "a customer saved after the team was loaded is still checked" do
    with_stripe do |stripe|
      stripe.add_subscription("sub_1", customer: "cus_1")
      Team.where(id: @team.id).update_all(stripe_customer_id: "cus_1")

      assert @team.destroy
      assert_equal ["sub_1"], stripe.cancelled
    end
  end

  test "closes a checkout that was started but not finished" do
    row = subscribe(nil, status: "initiated")
    with_stripe do |stripe|
      add_session(stripe, "cs_1", row)

      assert @team.destroy
      assert_equal "expired", stripe.sessions["cs_1"][:status]
      assert_team_gone
    end
  end

  test "cancels a checkout that was paid before we heard about it" do
    row = subscribe(nil, status: "initiated")
    with_stripe do |stripe|
      stripe.add_subscription("sub_new", customer: "cus_new")
      add_session(stripe, "cs_1", row, status: "complete", subscription: "sub_new")

      assert @team.destroy
      assert_equal ["sub_new"], stripe.cancelled
    end
  end

  test "remembers a subscription found through its checkout when it can't be cancelled" do
    row = subscribe(nil, status: "initiated")
    with_stripe do |stripe|
      stripe.add_subscription("sub_new", customer: "cus_new")
      add_session(stripe, "cs_1", row, status: "complete", subscription: "sub_new")
      stripe.fail_with(500, type: "api_error", message: "down", only: /DELETE/)

      assert_not @team.destroy
      assert_equal "sub_new", row.reload.stripe_subscription_id
    end
  end

  test "closes every checkout opened for a record, not just the newest" do
    row = subscribe(nil, status: "initiated")
    with_stripe do |stripe|
      %w[cs_1 cs_2].each { |id| add_session(stripe, id, row) }

      assert @team.destroy
      assert_equal %w[expired expired], stripe.sessions.values.pluck(:status)
    end
  end

  test "never lists the Stripe account's checkouts when we saved ours" do
    row = subscribe(nil, status: "initiated")
    with_stripe do |stripe|
      add_session(stripe, "cs_1", row)
      250.times { |n| stripe.add_session("cs_product_#{n}", client_reference_id: "x", success_url: "https://product.test/thanks") }

      assert @team.destroy
      assert_equal ["GET /v1/checkout/sessions/cs_1", "POST /v1/checkout/sessions/cs_1/expire"], stripe.paths
    end
  end

  test "a closed checkout can be opened again when the delete fails" do
    row = subscribe("sub_1", status: "initiated")
    row.update_columns(updated_at: 1.hour.ago)
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      add_session(stripe, "cs_1", row)
      stripe.fail_with(500, type: "api_error", message: "down", only: /DELETE/)

      assert_not @team.destroy
      assert_equal "expired", stripe.sessions["cs_1"][:status]
      assert_operator row.reload.updated_at, :>, 1.minute.ago
    end
  end

  test "deletes nothing when a checkout is paid just before we close it, and a second try works" do
    row = subscribe(nil)
    with_stripe do |stripe|
      stripe.add_subscription("sub_new")
      add_session(stripe, "cs_1", row)
      Stripe::Instrumentation.subscribe(:request_begin, :while_cancelling) do |event|
        stripe.sessions["cs_1"].merge!(status: "complete", subscription: "sub_new") if event.path.end_with?("/expire")
      end
      assert_refused "couldn't close checkout cs_1"

      assert Team.find(@team.id).destroy
      assert_equal ["sub_new"], stripe.cancelled
    end
  end

  test "a checkout from before we saved ids is found by our address, for a day" do
    row = subscribe(nil, status: "initiated")
    with_own_host("app.test") do
      with_stripe do |stripe|
        stripe.add_subscription("sub_paid", customer: "cus_paid")
        ours = return_address(row)
        stripe.add_session("cs_open", client_reference_id: row.id, success_url: ours)
        stripe.add_session("cs_paid", client_reference_id: row.id, success_url: ours, status: "complete", subscription: "sub_paid")
        stripe.add_session("cs_old", client_reference_id: row.id, success_url: ours, created: 25.hours.ago.to_i)

        assert @team.destroy
        assert_equal ["sub_paid"], stripe.cancelled
        assert_equal %w[expired complete open], stripe.sessions.values.pluck(:status)
      end
    end
  end

  # Bullet Train's id obfuscation is the same in every app, so another one on
  # the same Stripe account sends the same record id and the same path.
  test "leaves another Bullet Train app's checkouts alone" do
    row = subscribe(nil, status: "initiated")
    [["app.test", "https://other.test"], ["app.test", "https://app.test.other.test"], [nil, "https://other.test"]].each do |own_host, address|
      with_own_host(own_host) do
        with_stripe do |stripe|
          stripe.add_subscription("sub_theirs")
          stripe.add_session("cs_open", client_reference_id: row.id, success_url: return_address(row, address))
          stripe.add_session("cs_paid", client_reference_id: row.id, success_url: return_address(row, address), status: "complete", subscription: "sub_theirs")
          stripe.add_session("cs_odd", client_reference_id: row.id, success_url: "not a {url}")

          Billing::CancelTeamSubscriptions.new(@team).call
          assert_equal %w[open complete open], stripe.sessions.values.pluck(:status)
          assert_empty stripe.cancelled
        end
      end
    end
  end

  test "leaves other teams' checkouts and other apps' checkouts alone" do
    row = subscribe(nil, status: "initiated")
    other = create(:billing_stripe_subscription, team: create(:team), stripe_subscription_id: nil)
    with_stripe do |stripe|
      stripe.add_subscription("sub_other_app")
      add_session(stripe, "cs_ours", row)
      add_session(stripe, "cs_other_team", other)
      stripe.add_session("cs_other_app", client_reference_id: row.id, success_url: "https://other.test/thanks",
        status: "complete", subscription: "sub_other_app")

      assert @team.destroy
      assert_equal "open", stripe.sessions["cs_other_team"][:status]
      assert_empty stripe.cancelled
    end
  end

  test "deletes nothing when Stripe says no" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      stripe.fail_with(403, type: "invalid_request_error", message: "not allowed", only: /DELETE/)
      assert_refused "not allowed", PERMANENT
    end
  end

  test "deletes nothing when Stripe won't let us look the subscription up" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.fail_with(400, type: "invalid_request_error", message: "account restricted", only: %r{GET /v1/subscriptions})
      assert_refused "account restricted", PERMANENT
      stripe.fail_with(403, type: "invalid_request_error", message: "key not allowed", only: %r{GET /v1/subscriptions})
      @team.errors.clear
      assert_refused "key not allowed", PERMANENT
    end
  end

  test "deletes nothing when Stripe can't be reached" do
    subscribe("sub_1")
    with_stripe do
      Stripe.api_base = "http://127.0.0.1:1"
      assert_refused "APIConnectionError"
    end
  end

  # A real socket that never answers, with the retries the app really uses.
  test "one Stripe call that hangs gives up within 30 seconds" do
    subscribe("sub_1")
    configured = {retries: Stripe.max_network_retries, open: Stripe.open_timeout, read: Stripe.read_timeout}
    server = TCPServer.new("127.0.0.1", 0)
    connections = []
    accepting = Thread.new { loop { connections << server.accept } }
    with_stripe do
      Stripe.api_base = "http://127.0.0.1:#{server.addr[1]}"
      Stripe.max_network_retries = configured[:retries]
      Stripe.read_timeout = 0.2
      assert_refused "APIConnectionError"
    end
    assert_operator connections.size, :>=, 1
    assert_operator connections.size * (configured[:open] + configured[:read]), :<=, 30
  ensure
    Stripe.read_timeout = configured[:read]
    accepting.kill
    [server, *connections].each(&:close)
  end

  test "all the Stripe calls together have a time limit" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      stripe.slow = {only: //, seconds: 0.2}
      stub_const(Billing::CancelTeamSubscriptions, :TIME_LIMIT, 0.1.seconds) { assert_refused "TookTooLong" }
      assert_empty stripe.cancelled
    end
  end

  test "carries on when Stripe cancelled but the answer got lost" do
    subscribe("sub_1")
    read_timeout = Stripe.read_timeout
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      stripe.slow = {only: /DELETE/, seconds: 0.6}
      Stripe.read_timeout = 0.3

      assert @team.destroy
      assert_operator stripe.cancelled.size, :>, 1 # Ruby asked again by itself
      assert_team_gone
    end
  ensure
    Stripe.read_timeout = read_timeout
  end

  test "deletes nothing when another team has the same subscription" do
    subscribe("sub_1")
    create(:billing_stripe_subscription, team: create(:team), stripe_subscription_id: "sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      assert_refused "SharedBilling", PERMANENT
      assert_only_read stripe
    end
  end

  test "deletes nothing when another team has the same customer" do
    subscribe("sub_1")
    [@team, create(:team)].each { |team| team.update!(stripe_customer_id: "cus_1") }
    row = subscribe(nil, status: "active")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1", customer: "cus_1")
      add_session(stripe, "cs_1", row)
      assert_refused "SharedBilling", PERMANENT
      assert_only_read stripe
    end
  end

  test "deletes nothing when another team has the same customer, even with nothing to cancel" do
    [@team, create(:team)].each { |team| team.update!(stripe_customer_id: "cus_1") }
    with_stripe { assert_not @team.destroy }
    assert_equal [PERMANENT], @team.errors.full_messages
  end

  test "deletes nothing when the subscription belongs to another team's customer" do
    subscribe("sub_1")
    create(:team, stripe_customer_id: "cus_theirs")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1", customer: "cus_theirs")
      assert_refused "SharedBilling", PERMANENT
      assert_only_read stripe
    end
  end

  test "closes a checkout opened while the subscription was being cancelled" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      while_cancelling { add_session(stripe, "cs_late", subscribe(nil, status: "initiated")) }

      assert @team.destroy
      assert_equal "expired", stripe.sessions["cs_late"][:status]
      assert_team_gone
    end
  end

  test "cancels a checkout paid while the subscription was being cancelled" do
    subscribe("sub_1")
    with_stripe do |stripe|
      %w[sub_1 sub_late].each { |id| stripe.add_subscription(id) }
      while_cancelling { add_session(stripe, "cs_late", subscribe(nil), status: "complete", subscription: "sub_late") }

      assert @team.destroy
      assert_equal %w[sub_1 sub_late], stripe.cancelled
    end
  end

  test "says so in the log when a late checkout can't be closed" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      while_cancelling { add_session(stripe, "cs_late", subscribe(nil)) }
      stripe.fail_with(500, type: "api_error", message: "down", only: /expire/)

      log = capture_log { assert @team.destroy }
      assert_match(/team #{@team.id} deleted, but a checkout may still be open/, log)
    end
  end

  test "tells Sentry when a subscription that's active here is missing in Stripe" do
    {"active" => 1, "canceled" => 0}.each do |status, messages|
      @team = create(:team)
      subscribe("sub_gone_#{status}", status:)
      with_stripe do
        sent = capture_sentry { assert @team.destroy }
        assert_equal messages, sent.grep(/sub_gone_#{status}/).size
      end
    end
  end

  test "deletes nothing when there is a subscription but no Stripe key" do
    subscribe("sub_1")
    with_stripe do |stripe|
      Stripe.api_key = nil
      assert_refused "No API key", PERMANENT
      assert_empty stripe.requests
    end
  end

  test "deletes nothing when the subscription is still running after the cancel" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      stripe.failure = {only: /DELETE/, response: [200, {"content-type" => "application/json"}, [{id: "sub_1", object: "subscription", status: "active"}.to_json]]}
      assert_refused "sub_1 is active after cancelling"
    end
  end

  test "deletes nothing when the subscription exists in the other Stripe mode" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.fail_with(404, type: "invalid_request_error", code: "resource_missing", only: %r{/subscriptions/},
        message: "No such subscription: 'sub_1'; a similar object exists in live mode, but a test mode key was used to make this request.")
      assert_refused "live mode", PERMANENT
    end
  end

  test "destroy! raises when the subscription can't be cancelled" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.fail_with(500, type: "api_error", message: "down")
      assert_raises(ActiveRecord::RecordNotDestroyed) { @team.destroy! }
      assert Team.exists?(@team.id)
    end
  end

  test "a subscription already cancelled in Stripe doesn't block the delete" do
    subscribe("sub_1")
    with_stripe do |stripe|
      stripe.add_subscription("sub_1", status: "canceled")
      assert @team.destroy
      assert_empty stripe.cancelled
      assert_team_gone
    end
  end

  test "a subscription and customer no longer in Stripe don't block the delete" do
    subscribe("sub_gone")
    @team.update!(stripe_customer_id: "cus_gone")
    with_stripe do |stripe|
      stripe.fail_with(404, type: "invalid_request_error", code: "resource_missing", message: "No such customer: 'cus_gone'", only: %r{/subscriptions\z})
      assert @team.destroy
      assert_team_gone
    end
  end

  test "when our delete fails after the cancel, the team shows it and a second try works" do
    row = subscribe("sub_1")
    blocker = ->(team) { throw :abort }
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      Team.set_callback(:destroy, :before, blocker)
      assert_not @team.destroy
      Team.skip_callback(:destroy, :before, blocker)

      assert_equal "canceled", row.generic_subscription.reload.status
      assert_nil Team.find(@team.id).current_billing_subscription

      assert Team.find(@team.id).destroy
      assert_equal ["sub_1"], stripe.cancelled
      assert_team_gone
    end
  ensure
    Team.skip_callback(:destroy, :before, blocker, raise: false)
  end

  test "when the second of two cancels fails, the first one shows as canceled" do
    first, second = subscribe("sub_1"), subscribe("sub_2")
    with_stripe do |stripe|
      %w[sub_1 sub_2].each { |id| stripe.add_subscription(id) }
      stripe.fail_with(500, type: "api_error", message: "down", only: /DELETE.*sub_2/)

      assert_not @team.destroy
      assert_equal "canceled", first.generic_subscription.reload.status
      assert_equal "active", second.generic_subscription.reload.status
    end
  end

  test "talks to Stripe with no database transaction open" do
    subscribe("sub_1")
    open = []
    Stripe::Instrumentation.subscribe(:request_begin, :no_transaction) { open << Team.current_transaction.open? }
    with_stripe do |stripe|
      stripe.add_subscription("sub_1")
      assert @team.destroy
    end
    assert_not_empty open
    assert_not_includes open, true
  ensure
    Stripe::Instrumentation.unsubscribe(:request_begin, :no_transaction)
  end

  test "refuses to call Stripe from inside someone else's transaction" do
    subscribe("sub_1")
    with_stripe do |stripe|
      Team.transaction { assert_not @team.destroy }
      assert_empty stripe.requests
      assert Team.exists?(@team.id)
    end
  end

  test "a team that never paid is deleted without calling Stripe" do
    with_stripe do |stripe|
      assert @team.destroy
      assert_empty stripe.requests
      assert_team_gone
    end
  end

  test "a team that never paid can still be deleted inside a transaction" do
    Team.transaction { assert @team.destroy }
    assert_team_gone
  end

  test "a team is deleted when billing isn't set up" do
    before = Stripe.api_key
    Stripe.api_key = nil
    assert @team.destroy
    assert_team_gone
  ensure
    Stripe.api_key = before
  end

  test "a test that calls the real Stripe fails" do
    before = Stripe.api_key
    Stripe.api_key = "sk_test_fake"
    subscribe("sub_1")
    assert_raises(FakeStripe::RealNetworkCall) { @team.destroy }
  ensure
    Stripe.api_key = before
  end

  test "deletes that skip callbacks are refused by the database" do
    subscribe("sub_1")
    [-> { @team.delete }, -> { Team.where(id: @team.id).delete_all }].each do |delete|
      assert_raises(ActiveRecord::InvalidForeignKey) { Team.transaction(requires_new: true) { delete.call } }
    end
    assert Team.exists?(@team.id)
  end

  private

  def with_stripe(&) = FakeStripe.run(&)

  def subscribe(stripe_id, status: "active")
    create(:billing_stripe_subscription, team: @team, stripe_subscription_id: stripe_id).tap do |row|
      create(:billing_subscription, team: @team, provider_subscription: row, status:)
    end
  end

  # A checkout whose id we saved.
  def add_session(stripe, id, row, **)
    row.remember_checkout_session(id)
    stripe.add_session(id, client_reference_id: row.id, success_url: return_address(row), **)
  end

  def return_address(row, origin = "https://app.test")
    "#{origin}#{Rails.application.routes.url_helpers.refresh_account_billing_stripe_subscription_path(row)}?session_id={CHECKOUT_SESSION_ID}"
  end

  def with_own_host(host)
    routes = Rails.application.routes
    before = routes.default_url_options
    routes.default_url_options = {host:}.compact
    yield
  ensure
    routes.default_url_options = before
  end

  def assert_refused(reason, message = MESSAGE)
    before = [Team, Billing::Subscription, Billing::Stripe::Subscription].map(&:count)
    log = capture_log { assert_not @team.destroy }
    assert_equal before, [Team, Billing::Subscription, Billing::Stripe::Subscription].map(&:count)
    assert_equal [message], @team.errors.full_messages
    assert_equal ["active"], Billing::Subscription.where(team_id: @team.id).distinct.pluck(:status)
    assert_match(/team #{@team.id} not deleted.*#{Regexp.escape(reason)}/, log)
  end

  def assert_team_gone
    assert_not Team.exists?(@team.id)
    assert_empty Billing::Subscription.where(team_id: @team.id)
    assert_empty Billing::Stripe::Subscription.where(team_id: @team.id)
  end

  def assert_only_read(stripe)
    assert_empty stripe.paths.grep_v(/\AGET/)
  end

  # Runs the block once, just before the first cancel is sent.
  def while_cancelling(&block)
    Stripe::Instrumentation.subscribe(:request_begin, :while_cancelling) do |event|
      if event.method == :delete
        Stripe::Instrumentation.unsubscribe(:request_begin, :while_cancelling)
        block.call
      end
    end
  end

  def capture_sentry
    messages = []
    original = Sentry.method(:capture_message)
    Sentry.define_singleton_method(:capture_message) { |message, **| messages << message }
    yield
    messages
  ensure
    Sentry.define_singleton_method(:capture_message, original)
  end

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end
end
