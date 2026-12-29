# How fast one AWS account may send, in one region. Amazon counts every email
# an account sends, so everything that sends through it shares this row:
# campaigns, sequences, test sends, and any other team with the same account.
#
# Each email takes the next free slot (take_slot) and waits for it. When Amazon
# says "too fast" anyway, slow_down! halves the pace, and it climbs back over
# RECOVERY. Something else may be sending through the same account.
#
# When Amazon turns the whole account away, or stops answering, hold! keeps
# sequences back until held_until. Then one email goes first (unless_held), and
# the rest follow once Amazon has said something about it that isn't about the
# whole account (answered!). Campaigns don't look at the hold: they stop and
# carry on by themselves, see SendCampaignJob.
class Ses::Pace < ApplicationRecord
  self.table_name = "ses_paces"

  # Leaves room for what the account sends outside this app.
  SHARE = 0.8
  # Until Amazon has told us the account's own limit.
  UNKNOWN_MAX = 10.0
  SLOWEST_SHARE = 1.0 / 16
  RECOVERY = 10.minutes
  # Emails already on their way get "too fast" as well. That counts once.
  SLOW_DOWN_ONCE_IN = 2
  # More of a queue than this, and a sequence step gives up its worker.
  CROWDED = 5
  UNANSWERED_LIMIT = 3
  NOT_ANSWERING_HOLD = 10.minutes
  FIRST_TRY = 2.minutes
  CHECK_EVERY = 1.hour

  class << self
    # Its own method so tests don't have to wait.
    def pause(seconds) = sleep(seconds)

    # Nil for a team that has no AWS account.
    def for(team)
      config = team.ses_configuration
      return unless config&.configured?
      key = config.pace_key
      find_by(account_key: key) || create_or_find_by!(account_key: key)
    end

    # Asks Amazon for the account's limits. They only change how fast we send,
    # so when Amazon doesn't say, the send goes ahead with what we knew.
    def refresh(team)
      return if Rails.application.config.try(:ses_client) == :stub
      record(team, ask_limits(team)) if team.ses_configuration&.configured?
    rescue ActiveRecord::Encryption::Errors::Base => e
      Rails.logger.warn("[Ses::Pace] team=#{team.id}: couldn't read the team's keys: #{e.class}: #{e.message}")
      nil
    end

    # `account`: SES's answer to GetAccount. Without one, the account number is
    # still worth having: it's what tells that two teams share an account.
    def record(team, account)
      config = team.ses_configuration
      quota = account&.send_quota
      known = {
        aws_account_id: config.aws_account_id || Ses::ClientFor.account_id_for(team),
        quota_max_send_24h: quota&.max_24_hour_send&.to_i,
        quota_sent_last_24h: quota&.sent_last_24_hours&.to_i,
        quota_checked_at: (Time.current if quota)
      }.compact
      # Someone may have saved other keys while Amazon was answering.
      same_keys = config.class.transaction do
        next false unless config.class.lock.find(config.id).keys_digest == config.keys_digest
        config.update_columns(known) if known.any?
        true
      end
      return unless same_keys

      rate = quota&.max_send_rate.to_f
      self.for(team).tap do |pace|
        # Without an answer, another team on the account may still get one.
        pace.update_columns(max_per_second: rate, checked_at: Time.current) if rate.positive?
      end
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[Ses::Pace] team=#{team.id}: couldn't save the account's limits: #{e.class}: #{e.message}")
      nil
    end

    private

    # ArgumentError: a region that doesn't exist.
    def ask_limits(team)
      Ses::ClientFor.call(team, quick: true).get_account
    rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError, ArgumentError => e
      Rails.logger.warn("[Ses::Pace] team=#{team.id}: couldn't read the account's limits: #{e.class}: #{e.message}")
      nil
    end
  end

  def per_second(now = Time.now.to_f)
    full = (max_per_second || UNKNOWN_MAX) * SHARE
    return full unless slowed_to
    # Not below zero: the clock may have been set back since.
    [full, slowed_to + full * [now - slowed_at, 0].max / RECOVERY].min
  end

  # Books the next free slot and returns how many seconds away it is.
  def take_slot
    with_lock do
      now = Time.now.to_f
      # A clock that was set back would leave the next slot far in the future.
      start = [next_slot_at, now].max
      start = now if start > now + 1.hour
      update_columns(next_slot_at: start + 1 / per_second(now))
      start - now
    end
  end

  def wait_for_slot(longest: nil)
    seconds = [take_slot, longest].compact.min
    self.class.pause(seconds) if seconds.positive?
  end

  def crowded? = next_slot_at - Time.now.to_f > CROWDED

  def slow_down!
    with_lock do
      now = Time.now.to_f
      next if slowed_at && (now - slowed_at).between?(0, SLOW_DOWN_ONCE_IN)
      slowest = (max_per_second || UNKNOWN_MAX) * SHARE * SLOWEST_SHARE
      update_columns(slowed_to: [per_second(now) / 2, slowest].max, slowed_at: now)
    end
  end

  def hold!(reason, length)
    update_columns(held_until: length.from_now, hold_reason: reason)
  end

  def held?(now = Time.current) = held_until.present? && held_until > now

  # Runs the block, which sends one email, and returns its result. Nil, without
  # running it, while the account is on hold. When a hold has just run out,
  # only the first to ask gets through, and the others wait for its answer.
  def unless_held(now = Time.current)
    reload
    return yield if held_until.nil?
    return if held?(now)

    turn = now + FIRST_TRY
    return if self.class.where(id: id, held_until: held_until).update_all(held_until: turn).zero?
    begin
      yield
    ensure
      # Still ours, so Amazon never got the email. The next one may try.
      SesSender.note(self) { self.class.where(id: id, held_until: turn).update_all(held_until: now) }
    end
  end

  # Amazon took an email, or turned down just that one.
  def answered!
    return if held_until.nil? && unanswered_in_a_row.zero?
    update_columns(held_until: nil, hold_reason: nil, unanswered_in_a_row: 0)
  end

  # Amazon didn't say whether it took an email. Everyone mailed while it's
  # down counts as "may have it" and is never mailed again, so a few of these
  # in a row hold the rest back.
  def unanswered!(reason)
    with_lock do
      update_columns(unanswered_in_a_row: unanswered_in_a_row + 1)
      hold!(reason, NOT_ANSWERING_HOLD) if unanswered_in_a_row >= UNANSWERED_LIMIT
    end
  end

  # True for one caller an hour: that one refreshes the limits.
  def due_for_check?(now = Time.current)
    return false if checked_at && checked_at > now - CHECK_EVERY
    self.class.where(id: id, checked_at: checked_at).update_all(checked_at: now) == 1
  end
end
