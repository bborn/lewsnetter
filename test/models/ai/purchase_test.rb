# frozen_string_literal: true

require "test_helper"
require "support/ai_packs"

# Buying extra AI, against a Stripe on this machine. What must hold: AI only for
# money that is there, once, and nobody pays for nothing.
class AI::PurchaseTest < ActiveSupport::TestCase
  include AIPacks

  # The app calls Stripe outside of transactions and deletes whole teams.
  self.use_transactional_tests = false

  setup { @team = create(:team) }

  teardown do
    [AI::Purchase, AI::Credit, AI::Spend, AI::Key].each(&:delete_all)
    RubyLLM::ActiveRecord::Usage.delete_all
    Team.where(id: @team.id).delete_all
  end

  test "a checkout is one payment for the pack that is for sale" do
    FakeStripe.run do |stripe|
      assert_equal "https://checkout.example.test/cs_1", checkout
      sent = stripe.requests.last[:params]
      item = Array.wrap(sent["line_items"]).first.then { |i| (i.is_a?(Hash) && i.key?("0")) ? i["0"] : i }
      assert_equal ["payment", "500", "usd", "1"], [sent["mode"], item.dig("price_data", "unit_amount"), item.dig("price_data", "currency"), item["quantity"]]
      assert_equal ["a@example.com", nil, "false"], [sent["customer_email"], sent["customer"], sent.dig("adaptive_pricing", "enabled")]
      assert_nil sent.dig("payment_intent_data", "setup_future_usage")
      assert_nil sent["client_reference_id"], "That is how a subscription's checkout is found"
      assert_equal 0, balance
    end
  end

  test "a team that is a customer already pays as that customer" do
    @team.update!(stripe_customer_id: "cus_9")
    FakeStripe.run do |stripe|
      checkout
      assert_equal ["cus_9", nil], stripe.requests.last[:params].values_at("customer", "customer_email")
    end
  end

  test "paying adds the AI once, whoever hears of it first and however often" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      assert_equal 0, balance
      2.times { completed(purchase) }
      assert_equal :paid, purchase.sync
      AIPurchaseCheckJob.perform_now
      assert_equal 4, balance
      assert_equal [payment, nil], purchase.reload.values_at(:payment_intent_id, :check_at)
      assert_equal ["stripe:#{payment}"], AI::Credit.pluck(:reference)
    end
  end

  test "when no event comes, the hourly job finds the payment" do
    FakeStripe.run do |stripe|
      purchase, _ = buy(stripe)
      AIPurchaseCheckJob.perform_now
      assert_equal 0, balance, "Not in the first minutes"
      travel(10.minutes) { AIPurchaseCheckJob.perform_now }
      assert_equal 4, balance
      assert purchase.reload.paid_at
    end
  end

  test "one that can't be checked doesn't keep the others from it" do
    other = create(:team)
    FakeStripe.run do |stripe|
      purchase, _ = buy(stripe)
      buy(stripe, other)
      stripe.fail_with(500, type: "api_error", message: "down", only: /#{purchase.checkout_session_id}\z/)
      travel(10.minutes) { AIPurchaseCheckJob.perform_now }
      assert_equal [0, 4], [balance, balance(other)]
      stripe.failure = nil
      travel(70.minutes) { AIPurchaseCheckJob.perform_now }
      assert_equal 4, balance
    end
  ensure
    AI::Purchase.delete_all
    AI::Credit.delete_all
    other.delete
  end

  test "a payment that isn't what was asked for adds nothing" do
    FakeStripe.run do |stripe|
      purchase, _ = buy(stripe)
      stripe.sessions[purchase.checkout_session_id][:amount_total] = 100
      assert_raises(AI::Purchase::WrongAmount) { completed(purchase) }
      assert_equal 0, balance
      assert purchase.reload.check_at
    end
  end

  test "an unpaid checkout adds nothing and is forgotten once it is over" do
    FakeStripe.run do |stripe|
      checkout
      purchase = @team.ai_purchases.first
      assert_equal :open, purchase.sync
      stripe.sessions["cs_1"].merge!(status: "complete", payment_status: "unpaid")
      assert_equal :waiting, purchase.sync
      assert_raises(AI::Purchase::Refused) { checkout }
      stripe.sessions["cs_1"][:status] = "expired"
      travel(2.hours) { AIPurchaseCheckJob.perform_now }
      assert_equal [0, 0], [balance, AI::Purchase.count]
    end
  end

  test "what was used before the payment isn't paid from it" do
    used 5
    FakeStripe.run { |stripe| completed(buy(stripe).first) }
    assert_equal 4, balance
    used 1
    AI::Allowance.new(@team).settle
    assert_equal 3, balance
  end

  test "a team has one checkout at a time" do
    FakeStripe.run do |stripe|
      2.times { assert_equal "https://checkout.example.test/cs_1", checkout }
      assert_equal 1, stripe.sessions.size

      # The price changed.
      sell AI_PACK_PRICE: "6"
      assert_equal "https://checkout.example.test/cs_2", checkout
      assert_equal %w[expired open], stripe.sessions.values.pluck(:status)
      assert_equal [600], AI::Purchase.pluck(:price_cents)

      # Too close to its end.
      travel(40.minutes) { assert_equal "https://checkout.example.test/cs_3", checkout }

      # Paid, and nobody told us.
      stripe.pay("cs_3")
      assert_nil checkout
      assert_equal 4, balance
      assert_equal "https://checkout.example.test/cs_4", checkout
    end
  end

  test "two clicks at the same moment open one checkout" do
    FakeStripe.run do |stripe|
      stripe.slow = {only: %r{POST /v1/checkout/sessions\z}, seconds: 0.4}
      click = lambda do
        checkout(Team.find(@team.id))
      rescue AI::Purchase::Refused => refused
        refused
      end
      pages = Array.new(2) { Thread.new { Rails.application.executor.wrap(&click) } }.map(&:value)
      # Stripe turns the second away while it works on the first.
      opened, refused = pages.partition { |page| page.is_a?(String) }
      assert_equal ["https://checkout.example.test/cs_1"], opened
      assert_match "Another payment is being opened", refused.sole.message
      assert_equal [1, 1], [stripe.sessions.size, AI::Purchase.count]
      assert_equal ["open"], stripe.sessions.values.pluck(:status)
      assert_equal "https://checkout.example.test/cs_1", checkout, "The next click gets it"
    end
  end

  test "when Stripe doesn't open a checkout, the next try starts over" do
    FakeStripe.run do |stripe|
      stripe.fail_with(500, type: "api_error", message: "down")
      assert_raises(Stripe::APIError) { checkout }
      assert_equal 0, AI::Purchase.count
      stripe.failure = nil
      assert checkout
      assert_equal 2, stripe.requests.pluck(:idempotency_key).uniq.size
    end
  end

  test "who can't buy, and why" do
    cases = {
      /nothing to buy right now/ => -> { sell AI_MONTHLY_LIMIT_PER_TEAM: nil },
      /There is nothing to buy/ => -> { sell(**AIPacks::PACK.keys.index_with { nil }) },
      /its own key/ => -> { AI::Key.create!(team: @team, api_key: "sk-ant-api03-example-key", saved_at: Time.current) },
      /being deleted/ => -> { @team.update_columns(deletion_requested_at: Time.current) },
      /bank is looking/ => -> { AI::Purchase.create!(team: @team, price_cents: 500, currency: "usd", ai_micros: 1, paid_at: 2.months.ago, disputed: true) }
    }
    FakeStripe.run do |stripe|
      cases.each do |words, change|
        sell
        change.call
        assert_match words, assert_raises(AI::Purchase::Refused) { checkout(Team.find(@team.id)) }.message
        AI::Key.delete_all
        AI::Purchase.delete_all
        @team.update_columns(deletion_requested_at: nil)
      end
      ENV.delete("STRIPE_SECRET_KEY")
      sell
      assert_raises(AI::Purchase::Refused) { checkout }
      assert_empty stripe.requests
    end
  end

  test "the most a team can spend in a month" do
    sell AI_PACK_MONTHLY_MAX: "10"
    travel_to Time.utc(2027, 3, 31, 12)
    FakeStripe.run do |stripe|
      first = 2.times.map { buy(stripe).tap { |purchase, _| completed(purchase) } }.first
      assert_match "again on April 1", assert_raises(AI::Purchase::Refused) { checkout }.message
      stripe.refund(first.last)
      first.first.sync
      assert checkout, "Money that went back doesn't count"
      AI::Purchase.unpaid.delete_all
      buy(stripe).first.sync
      travel_to Time.utc(2027, 4, 1, 0, 1)
      assert checkout
    end
  end

  test "a refund takes the AI back, also when it comes before the payment does" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      stripe.refund(payment)
      event("charge.refunded", {id: "ch_1", payment_intent: payment})
      assert_equal 0, AI::Credit.count
      completed(purchase)
      assert_equal [0, 500], [balance, purchase.reload.refunded_cents]

      purchase, payment = buy(stripe)
      completed(purchase)
      used 3
      stripe.refund(payment, 250)
      2.times { event("charge.refunded", {id: "ch_2", payment_intent: payment}) }
      # $2 this month's, $1 of the pack, and $2 taken back.
      assert_equal 1, balance
    end
  end

  test "a refund Stripe couldn't tell us about is done an hour later" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      completed(purchase)
      stripe.refund(payment)
      stripe.fail_with(500, type: "api_error", message: "down")
      assert_raises(Stripe::APIError) { event("charge.refunded", {payment_intent: payment}) }
      stripe.failure = nil
      AIPurchaseCheckJob.perform_now
      assert_equal 0, balance
    end
  end

  test "a dispute takes the AI and stops buying until the bank decides" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      completed(purchase)
      dispute = lambda { |status|
        stripe.dispute(payment, status)
        event("charge.dispute.updated", {id: "dp_1", payment_intent: payment, status: status})
      }
      dispute.call("warning_needs_response")
      assert_equal 4, balance, "Only a question. The bank took nothing."
      dispute.call("needs_response")
      assert_equal [0, true], [balance, purchase.reload.disputed]
      assert_raises(AI::Purchase::Refused) { checkout }

      # The hourly job keeps an eye on it.
      stripe.dispute(payment, "won")
      travel(2.days) { AIPurchaseCheckJob.perform_now }
      assert_equal [4, false, nil], [balance, *purchase.reload.values_at(:disputed, :check_at)]
      2.times { dispute.call("won") }
      assert_equal 4, balance

      stripe.refund(payment)
      event("charge.refunded", {payment_intent: payment})
      assert_equal 0, balance
    end
  end

  test "a lost dispute keeps the AI, and the team can buy again" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      completed(purchase)
      stripe.dispute(payment, "lost")
      event("charge.dispute.closed", {payment_intent: payment})
      assert_equal 0, balance
      assert checkout
    end
  end

  test "deleting a team closes its checkout, and a payment that slips through goes back" do
    other = create(:team)
    FakeStripe.run do |stripe|
      checkout(other)
      other.destroy!
      assert_equal ["expired"], stripe.sessions.values.pluck(:status)

      stripe.fail_with(500, type: "api_error", message: "down", only: /expire/)
      checkout
      purchase = @team.ai_purchases.first
      assert @team.destroy, "Stripe being down doesn't keep the team"
      stripe.failure = nil
      payment = stripe.pay(purchase.checkout_session_id)
      2.times { completed(purchase) }
      AIPurchaseCheckJob.perform_now
      assert_equal [payment], stripe.refunds
      assert_equal 0, AI::Credit.count
    end
  end

  test "a refund or dispute for a team that is gone is done, so nothing keeps asking" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      completed(purchase)
      @team.destroy!
      stripe.refund(payment)
      assert_nothing_raised { event("charge.refunded", {payment_intent: payment}) }
      stripe.dispute(payment, "lost")
      assert_nothing_raised { event("charge.dispute.created", {payment_intent: payment}) }
      assert_equal [500, nil], purchase.reload.values_at(:refunded_cents, :check_at)
      assert_empty stripe.refunds
    end
  end

  test "a team deleted while its refund is handled is done too" do
    FakeStripe.run do |stripe|
      purchase, payment = buy(stripe)
      completed(purchase)
      stripe.refund(payment)
      take_back = AI::Allowance.instance_method(:take_back)
      AI::Allowance.define_method(:take_back) do |**options|
        Team.where(id: @team.id).delete_all
        take_back.bind_call(self, **options)
      end
      assert_nothing_raised { event("charge.refunded", {payment_intent: payment}) }
    ensure
      AI::Allowance.define_method(:take_back, take_back)
    end
  end

  test "events about other payments on the same Stripe account are left alone" do
    FakeStripe.run do |stripe|
      buy(stripe)
      event("charge.refunded", {id: "ch_9", payment_intent: "pi_other"})
      event("charge.refunded", {id: "ch_9", payment_intent: nil})
      event("checkout.session.completed", {id: "cs_other", mode: "payment", metadata: {}, client_reference_id: nil})
      assert_equal 0, balance
      assert_raises(AI::PurchaseEvents::UnknownPurchase) { event("checkout.session.completed", {id: "cs_x", mode: "payment", metadata: {ai_purchase: "1"}}) }
    end
  end
end
