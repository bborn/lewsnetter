# frozen_string_literal: true

module AI
  # One pack a team is paying for, or paid for, through a Stripe checkout for a
  # single payment. No card is saved.
  #
  # #sync asks Stripe how the payment stands and makes the team's AI match:
  # added when paid, taken back when refunded or disputed. The page people return
  # to, Stripe's events (AI::PurchaseEvents) and an hourly job
  # (AIPurchaseCheckJob) all call it. It never goes by what an event says, so
  # events can come twice, late, in any order, or not at all.
  #
  # Refunds are made in the Stripe dashboard.
  class Purchase < ApplicationRecord
    self.table_name = "ai_purchases"

    # Why a team can't buy now, in words for the person.
    class Refused < StandardError; end

    class WrongAmount < StandardError; end

    # Stripe closes the checkout after this. Half an hour is its shortest.
    OPEN_FOR = 1.hour
    # When the hourly job starts to ask about a checkout nobody came back from.
    FIRST_CHECK = 5.minutes
    # How long the hourly job keeps asking about a payment, once a day, in case
    # Stripe's event about a refund or dispute got lost. Most banks take disputes
    # for 120 days.
    WATCHED_FOR = 120.days
    # A dispute that is over. With any other status, now or in a later version of
    # Stripe, the bank has the money and may still decide either way.
    LOST = "lost"
    SETTLED = %w[won lost prevented].freeze
    # An inquiry. The bank took nothing.
    INQUIRY = "warning_"
    # How long a click waits for another one that is opening the same checkout.
    WAITS = 20
    WAIT = 0.25

    belongs_to :team, optional: true

    scope :paid, -> { where.not(paid_at: nil) }
    scope :unpaid, -> { where(paid_at: nil) }
    scope :to_check, -> { where(check_at: ..Time.current) }

    class << self
      # Returns the address of the Stripe page to pay on, or nil when the last
      # checkout turns out to be paid. Raises Refused.
      def checkout(team, email:, return_to:, back_to:)
        # Within a request Rails answers a repeated query from memory, and
        # another click may have opened a checkout meanwhile. The same in #sync.
        uncached { open_or_reuse(team, email: email, return_to: return_to, back_to: back_to) }
      end

      # Nobody should pay for a team that is being deleted. Whoever still does
      # gets the money back (#sync).
      def close_for(team)
        where(team_id: team.id).unpaid.each(&:close)
      end

      private

      def open_or_reuse(team, email:, return_to:, back_to:)
        pack = Pack.for_sale
        close_last(team, pack)&.then { |last| return last.paid_at ? nil : last.checkout_url }

        purchase = reserve(team, pack)
        purchase.open_checkout(email: email, return_to: return_to.call(purchase), back_to: back_to)
      end

      # A team has one checkout at a time. Returns the last one when it was paid,
      # or can still be used for the same pack. Otherwise it is gone after this.
      def close_last(team, pack)
        last = where(team_id: team.id).unpaid.first
        # Without a session, another click is opening it right now (#reserve).
        return if last&.checkout_session_id.nil?

        case last.sync
        when :paid then last
        when :waiting then raise Refused, "Your last payment is still being confirmed. Try again in a few minutes."
        when :open
          return last if pack && last.terms == pack.terms && last.created_at > (OPEN_FOR / 2).ago
          last if last.close == :paid
        end
      end

      # The row comes first, so that no payment can come in without one. A second
      # click finds the same row (#open_checkout).
      def reserve(team, pack)
        transaction do
          current = Team.lock.find_by(id: team.id)
          why = refusal(current, pack)
          raise Refused, why if why

          last = where(team_id: team.id).unpaid.first
          raise Refused, "Another payment is being opened. Try again in a minute." if last&.checkout_session_id
          next last if last && last.terms == pack.terms && last.created_at > 1.minute.ago

          last&.delete
          create!(team: current, check_at: FIRST_CHECK.from_now, **pack.terms)
        end
      end

      def refusal(team, pack)
        return "That team is being deleted." if team.nil? || team.deleting?

        access = Access.new(team)
        return "Your team uses its own key, so there is nothing to buy." if access.key == :team
        return "There is nothing to buy right now." unless pack && access.limited?
        return "The bank is looking into one of your team's payments. You can buy again when that is settled." if where(team_id: team.id, disputed: true).exists?

        month = Time.current.utc.beginning_of_month
        spent = where(team_id: team.id, currency: pack.currency, paid_at: month..).sum("price_cents - refunded_cents")
        "Your team can't buy more this month. You can again on #{month.next_month.strftime("%B %-d")}." if pack.monthly_max && spent + pack.price_cents > pack.monthly_max * 100
      end
    end

    attr_reader :checkout_url

    def terms = {price_cents: price_cents, currency: currency, ai_micros: ai_micros}

    def price_text = Pack.money(price_cents, currency)

    # Returns where to pay.
    def open_checkout(email:, return_to:, back_to:)
      session = ::Stripe::Checkout::Session.create({
        mode: "payment",
        payment_method_types: ["card"],
        line_items: [{quantity: 1, price_data: {currency: currency, unit_amount: price_cents, product_data: {name: "Extra AI for #{Brand.name}"}}}],
        # Refunds and disputes are then in the currency and amount of the row.
        adaptive_pricing: {enabled: false},
        metadata: {ai_purchase: id},
        payment_intent_data: {metadata: {ai_purchase: id}},
        expires_at: (created_at + OPEN_FOR).to_i,
        success_url: return_to,
        cancel_url: back_to
      }.merge(team.stripe_customer_id ? {customer: team.stripe_customer_id} : {customer_email: email}),
        idempotency_key: "ai-purchase-#{id}-#{created_at.iso8601(6)}")

      # The team may have been deleted, or the row given up, while Stripe answered.
      saved = self.class.unpaid.where(id: id, team_id: team_id, checkout_session_id: [nil, session.id]).update_all(checkout_session_id: session.id)
      return session.url if saved == 1

      ::Stripe::Checkout::Session.expire(session.id)
      raise Refused, "The payment page couldn't be opened. Try again."
    rescue ::Stripe::StripeError => error
      # Another click used the key first, maybe another admin's.
      return wait_for_other_click if error.http_status == 409 || error.is_a?(::Stripe::IdempotencyError)

      self.class.unpaid.where(id: id, checkout_session_id: nil).delete_all
      raise
    end

    # Returns :paid, :open, :waiting (Stripe hasn't got the money yet) or :gone
    # (it was never paid, and can't be any more; the row is deleted).
    def sync
      self.class.uncached do
        # Again when Stripe told us something new meanwhile.
        3.times { compare_with_stripe&.then { |state| return state } }
      end
      :waiting
    rescue ActiveRecord::RecordNotFound
      :gone
    end

    # Makes sure it can't be paid any more. Returns what #sync does.
    def close
      return give_up if checkout_session_id.nil?

      ::Stripe::Checkout::Session.expire(checkout_session_id)
      give_up
    rescue ::Stripe::InvalidRequestError
      # Only an open one can be closed.
      sync
    end

    private

    def wait_for_other_click
      WAITS.times do
        sleep WAIT
        reload
        return checkout_url if checkout_session_id && sync == :open
      end
      raise Refused, "Another payment is being opened. Try again in a minute."
    rescue ActiveRecord::RecordNotFound
      raise Refused, "The payment page couldn't be opened. Try again."
    end

    # Returns nil when the answer is already old.
    def compare_with_stripe
      reload
      asked_for = check_at
      return give_up if checkout_session_id.nil?

      session = ::Stripe::Checkout::Session.retrieve({id: checkout_session_id, expand: ["payment_intent.latest_charge"]})
      @checkout_url = session.url if session.respond_to?(:url)
      return give_up if session.status == "expired"
      return :open if session.status == "open"
      return :waiting unless session.payment_status == "paid"

      unless session.amount_total == price_cents && session.currency == currency
        raise WrongAmount, "#{checkout_session_id} is #{session.amount_total} #{session.currency}, not #{price_cents} #{currency}"
      end

      record(session.payment_intent, asked_for)
    rescue ::Stripe::InvalidRequestError => error
      raise unless error.code == "resource_missing" && !other_mode?(error)
      # Another Stripe account's, or a test one after the switch to a live key.
      Rails.logger.warn("[ai] Stripe has no #{checkout_session_id} (purchase #{id})")
      paid_at ? update_columns(check_at: nil) && :paid : give_up
    end

    # Our key is for the wrong mode, and somebody may pay this checkout. A test
    # one is nobody's money.
    def other_mode?(error)
      error.message.include?("similar object exists") &&
        !(checkout_session_id.start_with?("cs_test_") && ::Stripe.api_key.to_s.match?(/\A[rs]k_live_/))
    end

    def give_up
      self.class.unpaid.where(id: id).delete_all
      :gone
    end

    # Writes down where the money is, and makes the team's AI match, all at once.
    def record(intent, asked_for)
      charge = intent.latest_charge
      disputes = charge.disputed ? ::Stripe::Dispute.list(payment_intent: intent.id, limit: 100).data : []
      disputes = disputes.reject { |dispute| dispute.status.start_with?(INQUIRY) }
      unsettled = disputes.any? { |dispute| SETTLED.exclude?(dispute.status) }
      taken = disputes.select { |dispute| dispute.status == LOST || SETTLED.exclude?(dispute.status) }.sum { |dispute| cents(dispute) }
      refunded = charge.amount_refunded

      if paid_at.nil? && team.nil? && unsettled
        # Stripe refuses a refund until the bank has decided.
        self.class.where(id: id, check_at: asked_for).update_all(check_at: 1.day.from_now)
        return :waiting
      elsif paid_at.nil? && team.nil? && refunded + taken == 0
        give_back(intent)
        refunded = price_cents
      end

      transaction do
        lock!
        # Both can have changed while Stripe answered.
        next if check_at != asked_for || (paid_at.nil? && team.nil? && refunded + taken == 0)

        allowance.add(dollars(ai_micros), reference: "stripe:#{intent.id}") if paid_at.nil? && team
        gone = [refunded + taken, price_cents].min
        self.paid_at ||= Time.current
        watched = unsettled || (team && gone < price_cents && paid_at > WATCHED_FOR.ago)
        update!(payment_intent_id: intent.id, refunded_cents: refunded, disputed: unsettled, check_at: (1.day.from_now if watched))
        allowance.take_back(reference: "stripe:#{intent.id}", total: dollars(ai_micros * gone / price_cents)) if team
        :paid
      end
    end

    # Usually the whole payment. A bank can dispute part of it, or count in its
    # own currency.
    def cents(dispute) = (dispute.currency == currency) ? dispute.amount : price_cents

    # Somebody paid for a team that is gone.
    def give_back(intent)
      ::Stripe::Refund.create({payment_intent: intent.id}, idempotency_key: "ai-purchase-refund-#{id}-#{created_at.iso8601(6)}")
      Rails.logger.info("[ai] refunded #{intent.id}, its team is gone")
    end

    def allowance = Allowance.new(team)

    def dollars(micros) = BigDecimal(micros) / Allowance::MICROS
  end
end
