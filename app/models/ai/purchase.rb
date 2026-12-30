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
    # The bank has the money back, for now or for good. An inquiry ("warning_")
    # takes nothing.
    MONEY_GONE = %w[needs_response under_review lost].freeze
    UNSETTLED = %w[needs_response under_review].freeze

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
      # click finds the same row, and Stripe gives it the same checkout.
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
      # Stripe is still opening it for the other click, which keeps the row.
      raise Refused, "Another payment is being opened. Try again in a minute." if error.http_status == 409

      self.class.unpaid.where(id: id, checkout_session_id: nil).delete_all
      raise
    end

    # Returns :paid, :open, :waiting (Stripe hasn't got the money yet) or :gone
    # (it was never paid, and can't be any more; the row is deleted).
    def sync = self.class.uncached { compare_with_stripe }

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

      paid(session.payment_intent)
      # Unless Stripe told us something new meanwhile.
      self.class.where(id: id, check_at: asked_for).update_all(check_at: (1.day.from_now if disputed))
      :paid
    rescue ::Stripe::InvalidRequestError => error
      raise unless error.code == "resource_missing"
      # Another Stripe account's, or a test one after the switch to a live key.
      Rails.logger.warn("[ai] Stripe has no #{checkout_session_id} (purchase #{id})")
      paid_at ? update_columns(check_at: nil) && :paid : give_up
    end

    def give_up
      self.class.unpaid.where(id: id).delete_all
      :gone
    end

    def paid(intent)
      return give_back(intent) if paid_at.nil? && team.nil?

      credit = {reference: "stripe:#{intent.id}"}
      if paid_at.nil?
        # First, because adding twice changes nothing, and forgetting to would.
        allowance.add(dollars(ai_micros), **credit)
        update!(paid_at: Time.current, payment_intent_id: intent.id)
      end

      charge = intent.latest_charge
      disputes = charge.disputed ? ::Stripe::Dispute.list(payment_intent: intent.id, limit: 100).data.map(&:status) : []
      update!(refunded_cents: charge.amount_refunded, disputed: disputes.intersect?(UNSETTLED))
      adjust(credit, disputes) if team
    rescue Allowance::Mismatch
      # The team was deleted meanwhile, and its AI with it.
      raise if Team.exists?(team_id)
    end

    # Takes back the AI for money that went back.
    def adjust(credit, disputes)
      won = {reference: "#{credit[:reference]}:won"}
      if disputes.intersect?(MONEY_GONE)
        allowance.take_back(**credit)
        allowance.take_back(**won) if Credit.exists?(won)
        return
      end

      refunded = ai_micros * refunded_cents / price_cents
      allowance.take_back(**credit, total: dollars(refunded)) if refunded.positive?

      # The bank decided for us, so the team gets back what the dispute took.
      row = Credit.find_by!(credit)
      unused = row.amount_micros - row.used_micros
      returned = Credit.find_by(won)
      if returned
        rest = refunded - (unused - returned.amount_micros)
        allowance.take_back(**won, total: dollars(rest)) if rest.positive?
      elsif disputes.include?("won") && (due = row.taken_back_micros - [refunded, unused].min).positive?
        allowance.add(dollars(due), **won)
      end
    end

    # Somebody paid for a team that is gone.
    def give_back(intent)
      if intent.latest_charge.amount_refunded.zero?
        ::Stripe::Refund.create({payment_intent: intent.id}, idempotency_key: "ai-purchase-refund-#{id}-#{created_at.iso8601(6)}")
        Rails.logger.info("[ai] refunded #{intent.id}, its team is gone")
      end
      update!(paid_at: Time.current, payment_intent_id: intent.id, refunded_cents: price_cents)
    end

    def allowance = Allowance.new(team)

    def dollars(micros) = BigDecimal(micros) / Allowance::MICROS
  end
end
