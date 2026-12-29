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

  def initialize(team)
    @team_id = team.id
    @closed_session_ids = []
    reread
  end

  # From the database: the team may have started paying since it was loaded.
  def reread
    @customer_id = Team.where(id: @team_id).pick(:stripe_customer_id)
    @rows = Billing::Stripe::Subscription.where(team_id: @team_id).order(:id).includes(:generic_subscription).to_a
  end

  def needed? = @rows.any? || @customer_id.present?

  def call
    return unless needed?
    # Stripe can take seconds, and SQLite has one writer.
    raise "Can't cancel Stripe subscriptions inside a transaction" if Team.current_transaction.open?

    start_clock
    stop_charges(checkouts, @rows.map(&:stripe_subscription_id) + customer_subscription_ids)
  end

  # Run again once the rows are gone: someone may have opened a checkout while
  # we were cancelling. The rows are the ones `reread` saw during the delete.
  def close_late_checkouts
    @rows_deleted = true
    start_clock
    stop_charges(checkouts, [])
  end

  private

  def stop_charges(checkouts, subscription_ids)
    ids = (subscription_ids + checkouts.map { |_row, session| session.subscription }).compact_blank.uniq
    subscriptions = ids.index_with { |id| find_subscription(id) }
    refuse_shared_billing(subscriptions)

    # Checkouts first, so nobody can pay for one after we looked.
    checkouts.each { |row, session| (session.status == "open") ? close(session, row) : link(session, row) }
    subscriptions.each { |id, subscription| cancel(id, subscription) }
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

  def checkout_sessions(row)
    return unsaved_checkout_sessions(row) if row.checkout_session_ids.empty?
    (row.checkout_session_ids - @closed_session_ids).filter_map do |id|
      unless_missing(id) { ::Stripe::Checkout::Session.retrieve(id) }
    end
  end

  # Checkouts opened before we saved their ids. Stripe closes a checkout after
  # 24 hours, so this can go a day after it ships. Another Bullet Train app can
  # have the same record id and the same path, so the host must be ours too.
  def unsaved_checkout_sessions(row)
    host = Rails.application.routes.default_url_options[:host]
    return [] if host.blank?
    path = Rails.application.routes.url_helpers.refresh_account_billing_stripe_subscription_path(row)
    return_address = %r{\Ahttps?://#{Regexp.escape(host)}(:\d+)?#{Regexp.escape(path)}\?}

    sessions = every { ::Stripe::Checkout::Session.list(created: {gte: 24.hours.ago.to_i}, limit: 100) }
    sessions.select { |session| session.client_reference_id == row.id.to_s && return_address.match?(session.success_url.to_s) }
  end

  # Includes subscriptions we have no row for.
  def customer_subscription_ids
    return [] if @customer_id.blank?
    unless_missing(@customer_id) do
      every { ::Stripe::Subscription.list(customer: @customer_id, limit: 100) }.map(&:id)
    end || []
  end

  def close(session, row)
    in_time { ::Stripe::Checkout::Session.expire(session.id) }
    @closed_session_ids << session.id
    # Checkout builds its Stripe idempotency key from updated_at. With the same
    # key, Stripe would answer with the session we just closed.
    row.touch unless @rows_deleted
  rescue ::Stripe::InvalidRequestError => error
    # Only open sessions can be closed, so this one was just paid.
    raise StillCharging, "couldn't close checkout #{session.id}: #{error.message}"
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
    @deadline = now + TIME_LIMIT
  end

  def in_time
    raise TookTooLong, "Stripe took more than #{TIME_LIMIT.to_i} seconds" if now > @deadline
    yield
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
