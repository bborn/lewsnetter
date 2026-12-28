# Makes sure Stripe will never charge a team again, so its billing rows can go.
#
# Asks Stripe instead of trusting our copy, which can be behind: a webhook may
# be late, and some Stripe statuses (paused) have no local one. Raises if
# anything might still charge.
class Billing::CancelTeamSubscriptions
  class StillCharging < StandardError; end

  # Every other Stripe status can still charge, now or later.
  ENDED = %w[canceled incomplete_expired].freeze

  # No refund for the unused time, and no last invoice.
  CANCEL_OPTIONS = {prorate: false, invoice_now: false}.freeze

  def self.call(team) = new(team).call

  def initialize(team)
    # Read again: the team may have started paying since it was loaded.
    @team_id = team.id
    @customer_id = Team.where(id: team.id).pick(:stripe_customer_id)
    @rows = Billing::Stripe::Subscription.where(team_id: team.id).order(:id).to_a
  end

  def call
    return if @rows.empty? && @customer_id.blank?
    # Stripe can take seconds, and SQLite has one writer.
    raise "Can't cancel Stripe subscriptions inside a transaction" if Team.current_transaction.open?

    # Checkouts first, so nobody can pay for one after we looked.
    expire_open_checkouts
    link_finished_checkouts
    subscription_ids.each { |id| cancel(id) }
  end

  private

  def expire_open_checkouts
    checkouts("open") { |session| ::Stripe::Checkout::Session.expire(session.id) }
  end

  # Someone paid, but we never heard about it. Save the id before cancelling.
  def link_finished_checkouts
    checkouts("complete") do |session, row|
      next if session.subscription.blank?
      row.update!(stripe_subscription_id: session.subscription) if row.stripe_subscription_id.blank?
      extra_subscription_ids << session.subscription
    end
  end

  # We don't store Checkout Session ids, so find ours by what the checkout
  # sent: the row's id, plus our return path in case another app shares the
  # Stripe account.
  def checkouts(status)
    return if @rows.empty?
    since = @rows.map(&:created_at).min - 1.hour
    ::Stripe::Checkout::Session.list(status:, created: {gte: since.to_i}, limit: 100).auto_paging_each do |session|
      row = @rows.find { |candidate| session.client_reference_id == candidate.id.to_s }
      yield session, row if row && session.success_url.to_s.include?(return_path(row))
    end
  end

  def return_path(row)
    Rails.application.routes.url_helpers.refresh_account_billing_stripe_subscription_path(row)
  end

  def subscription_ids
    (@rows.map(&:stripe_subscription_id) + extra_subscription_ids + customer_subscription_ids).compact_blank.uniq
  end

  def extra_subscription_ids = @extra_subscription_ids ||= []

  # Includes subscriptions we have no row for.
  def customer_subscription_ids
    return [] if @customer_id.blank?
    unless_missing(@customer_id) do
      ::Stripe::Subscription.list(customer: @customer_id, limit: 100).auto_paging_each.map(&:id)
    end || []
  end

  def cancel(id)
    subscription = unless_missing(id) { ::Stripe::Subscription.retrieve(id) }
    if subscription && ENDED.exclude?(subscription.status)
      subscription = ::Stripe::Subscription.cancel(id, CANCEL_OPTIONS)
      raise StillCharging, "#{id} is #{subscription.status} after cancelling" if ENDED.exclude?(subscription.status)
      Rails.logger.info("[billing] cancelled #{id} for team #{@team_id}")
    end
    # Saved one by one, so the team shows the truth if a later step fails.
    @rows.each { |row| row.generic_subscription&.update!(status: "canceled") if row.stripe_subscription_id == id }
  end

  # Stripe also answers "missing" when it has the object but our key is for
  # the other mode (test or live). That one can still charge.
  def unless_missing(id)
    yield
  rescue ::Stripe::InvalidRequestError => error
    raise if error.code != "resource_missing" || error.message.include?("similar object exists")
    Rails.logger.warn("[billing] Stripe has no #{id} (team #{@team_id}), nothing to cancel")
    nil
  end
end
