# Makes sure Stripe will never charge a team again, so its billing rows can go.
#
# Asks Stripe instead of trusting our copy, which can be behind: a webhook may
# be late, and some Stripe statuses (paused) have no local one. Raises if
# anything might still charge.
#
# Reads everything first, and changes nothing in Stripe unless all of it is this
# team's. The Stripe account can be shared with other apps too.
class Billing::CancelTeamSubscriptions
  class StillCharging < StandardError; end
  class TookTooLong < StandardError; end
  class SharedBilling < StandardError; end

  # Trying again won't help with these.
  PERMANENT_ERRORS = [SharedBilling, ::Stripe::AuthenticationError, ::Stripe::PermissionError, ::Stripe::InvalidRequestError].freeze

  # Every other Stripe status can still charge, now or later.
  ENDED = %w[canceled incomplete_expired].freeze

  # No refund for the unused time, and no last invoice.
  CANCEL_OPTIONS = {prorate: false, invoice_now: false}.freeze

  # For all the calls together. Checked before each one, and one call can take
  # 20 seconds (see config/initializers/stripe.rb).
  TIME_LIMIT = 2.minutes

  # For `close_checkouts`, which runs in a web request: with the 20 seconds one
  # call can take, it's over before the proxy gives up at 30.
  WEB_TIME_LIMIT = 8.seconds

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # With a row, only looks at that one and its checkouts.
  def initialize(team, row: nil)
    @team_id = team.id
    @row_id = row&.id
    @closed_session_ids = []
    reread
  end

  # From the database: the team may have started paying since it was loaded.
  def reread
    @state = current_state
    @customer_id = Team.where(id: @team_id).pick(:stripe_customer_id) unless @row_id
    @rows = Billing::Stripe::Subscription.where({team_id: @team_id, id: @row_id}.compact).order(:id).includes(:generic_subscription).to_a
  end

  # Whether a checkout was opened or paid since we read the rows. One we forgot
  # since then doesn't count.
  def changed?
    current_state.any? do |id, (subscription_id, session_ids)|
      old_subscription_id, old_session_ids = @state[id]
      old_session_ids.nil? || subscription_id != old_subscription_id || (session_ids - old_session_ids).any?
    end
  end

  def needed? = @rows.any? || @customer_id.present?

  def call
    return unless needed?
    refuse_transaction
    start_clock
    stop_charges(checkouts, known_subscription_ids)
  end

  # For when nobody asked to cancel anything. Raises StillCharging if there's a
  # subscription that can charge, and otherwise makes sure none can start.
  def close_checkouts(deadline: self.class.now + WEB_TIME_LIMIT)
    return unless needed?
    refuse_transaction
    @deadline = deadline
    found = checkouts
    find_subscriptions(found, known_subscription_ids).each do |id, subscription|
      report_missing(id) if subscription.nil?
      raise StillCharging, "#{id} is #{subscription.status}" if subscription && ENDED.exclude?(subscription.status)
    end
    found.each { |row, session| close(session, row) if session.status == "open" }
  end

  # Run again once the rows are gone: someone may have opened a checkout while
  # we were cancelling. The rows are the ones `reread` saw during the delete.
  def close_late_checkouts
    @rows_deleted = true
    start_clock
    stop_charges(checkouts, [])
  end

  private

  def current_state
    Billing::Stripe::Subscription.where({team_id: @team_id, id: @row_id}.compact)
      .pluck(:id, :stripe_subscription_id, :checkout_session_ids).to_h { |id, *state| [id, state] }
  end

  def stop_charges(checkouts, subscription_ids)
    subscriptions = find_subscriptions(checkouts, subscription_ids)
    refuse_shared_billing(subscriptions)

    # Checkouts first, so nobody can pay for one after we looked.
    checkouts.each { |row, session| (session.status == "open") ? close(session, row) : link(session, row) }
    subscriptions.each { |id, subscription| cancel(id, subscription) }
  end

  def known_subscription_ids
    @rows.map(&:stripe_subscription_id) + customer_subscription_ids
  end

  def find_subscriptions(checkouts, ids)
    (ids + checkouts.map { |_row, session| session.subscription }).compact_blank.uniq.index_with { |id| find_subscription(id) }
  end

  # Stripe can take seconds, and SQLite has one writer.
  def refuse_transaction
    raise "Can't call Stripe inside a transaction" if Team.current_transaction.open?
  end

  def refuse_shared_billing(subscriptions)
    customer_ids = [@customer_id, *subscriptions.values.compact.map(&:customer)].compact_blank.uniq
    return unless Billing::Stripe::Subscription.where.not(team_id: @team_id).exists?(stripe_subscription_id: subscriptions.keys) ||
      Team.where.not(id: @team_id).exists?(stripe_customer_id: customer_ids)

    raise SharedBilling, "another team uses the same subscription or customer (#{[*subscriptions.keys, *customer_ids].join(", ")})"
  end

  # Pairs of our row and its Checkout Session, without the ones already done.
  def checkouts
    pairs = @rows.flat_map { |row| checkout_sessions(row).map { |session| [row, session] } }
    pairs.reject { |_row, session| @closed_session_ids.include?(session.id) }
  end

  # By the ids we saved, never by listing: the Stripe account can be shared with
  # other apps. A checkout opened before we saved ids isn't found, and Stripe
  # closes it within 24 hours. If it's paid after the team is gone, the webhook
  # reports it (see Billing::ChecksUnknownSubscriptions).
  def checkout_sessions(row)
    (row.checkout_session_ids - @closed_session_ids).filter_map do |id|
      next if test_session_with_live_key?(id)
      session = unless_missing(id) { ::Stripe::Checkout::Session.retrieve(id) }
      next session unless session.nil? || session.status == "expired"
      # Right away, so a long list gets shorter even if we run out of time.
      forget(id, row)
    end
  end

  def forget(session_id, row)
    row.forget_checkout_session(session_id) unless @rows_deleted
    nil
  end

  # A live key can't open or close a test checkout, and nobody can be charged
  # through one. A live checkout with a test key is never skipped: somebody may
  # pay it, so Stripe's error has to stop us.
  def test_session_with_live_key?(session_id)
    session_id.start_with?("cs_test_") && ::Stripe.api_key.to_s.match?(/\A[rs]k_live_/)
  end

  # Includes subscriptions we have no row for.
  def customer_subscription_ids
    return [] if @customer_id.blank?
    unless_missing(@customer_id) do
      every { ::Stripe::Subscription.list(customer: @customer_id, limit: 100) }.map(&:id)
    end || []
  end

  def close(session, row)
    expire(session.id)
    @closed_session_ids << session.id
    forget(session.id, row)
  end

  # Only open sessions can be closed. If this one no longer is, someone paid it
  # just now, or another request closed it (a double click).
  def expire(session_id)
    in_time { ::Stripe::Checkout::Session.expire(session_id) }
  rescue ::Stripe::InvalidRequestError => error
    session = unless_missing(session_id) { ::Stripe::Checkout::Session.retrieve(session_id) }
    raise StillCharging, "couldn't close checkout #{session_id}: #{error.message}" unless session&.status == "expired"
  end

  # Someone may have paid without us hearing. Save the id before cancelling.
  def link(session, row)
    @closed_session_ids << session.id
    return if @rows_deleted || session.subscription.blank? || row.stripe_subscription_id.present?
    row.update!(stripe_subscription_id: session.subscription)
  end

  def cancel(id, subscription)
    if subscription.nil?
      report_missing(id)
    elsif ENDED.exclude?(subscription.status)
      cancel_in_stripe(id)
      Rails.logger.info("[billing] cancelled #{id} for team #{@team_id}")
    end
    return if @rows_deleted

    # Saved one by one, so the team shows the truth if a later step fails.
    @rows.each { |row| row.generic_subscription&.update!(status: "canceled") if row.stripe_subscription_id == id }
  end

  def cancel_in_stripe(id)
    status = in_time { ::Stripe::Subscription.cancel(id, CANCEL_OPTIONS) }.status
    raise StillCharging, "#{id} is #{status} after cancelling" if ENDED.exclude?(status)
  rescue ::Stripe::StripeError => error
    # Stripe may have cancelled it and only the answer got lost, or someone
    # else cancelled it just now. Look before calling it a failure.
    subscription = find_subscription(id)
    raise error if subscription && ENDED.exclude?(subscription.status)
  end

  def find_subscription(id)
    unless_missing(id) { ::Stripe::Subscription.retrieve(id) }
  end

  # Fine if someone removed it in Stripe. But if we think it's running, our key
  # may be for the wrong Stripe account.
  def report_missing(id)
    running = @rows.any? { |row| row.stripe_subscription_id == id && row.generic_subscription&.active? }
    Sentry.capture_message("Stripe has no #{id}, but it was active here (team #{@team_id})") if running
  end

  # Stripe also answers "missing" when it has the object but our key is for
  # the other mode (test or live). That one can still charge.
  def unless_missing(id)
    in_time { yield }
  rescue ::Stripe::InvalidRequestError => error
    raise if error.code != "resource_missing" || error.message.include?("similar object exists")
    Rails.logger.warn("[billing] Stripe has no #{id} (team #{@team_id})")
    nil
  end

  # Every item on every page.
  def every
    in_time { yield }.auto_paging_each.map { |item| in_time { item } }
  end

  def start_clock
    @deadline = self.class.now + TIME_LIMIT
  end

  def in_time
    raise TookTooLong, "Stripe took too long to answer" if self.class.now > @deadline
    yield
  end
end
