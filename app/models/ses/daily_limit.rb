# How much of a campaign its AWS account may still send. Amazon counts the
# emails of the last 24 hours, whoever sent them, and refuses everything once
# the limit is reached: also the sequences on the same account. So a campaign
# that doesn't fit isn't started, or is spread over several days.
#
# Amazon has the last word. When it says the day is used up, SendCampaignJob
# stops the send whatever we counted here.
class Ses::DailyLimit
  include ActionView::Helpers::NumberHelper

  # What a campaign that is spread leaves for sequences and test sends.
  KEPT_FREE = 0.1
  # With less of the day than this free, a part waits until there is more.
  SMALLEST_PART = 0.1
  # What was sent longer ago than this may have left the 24 hours by now.
  FRESH_FOR = 1.hour

  MAY_SEND = "this AWS account may send"

  # Is that text one of ours? It has the numbers of the moment in it.
  def self.problem?(text) = text.to_s.include?(MAY_SEND)

  # Nil when there's no limit, or Amazon hasn't told us.
  def self.for(campaign)
    config = campaign.team.ses_configuration
    new(campaign, config) if config&.configured? && config.quota_max_send_24h.to_i.positive?
  rescue ActiveRecord::Encryption::Errors::Base
    nil
  end

  def initialize(campaign, config)
    @campaign = campaign
    @config = config
  end

  def max = @config.quota_max_send_24h

  # What this campaign can have now.
  def left = @left ||= [max - sent - taken, 0].max

  # The most a campaign that is spread sends in a day.
  def whole_day = max - (max * KEPT_FREE).floor

  # How many emails it may send now when it's spread, to get to `people`.
  def part(people)
    free = [left - (max - whole_day), 0].max
    enough = [people, (whole_day * SMALLEST_PART).ceil].min
    return 0 if free < enough
    free
  end

  # For a later day, the first part is a whole day's too.
  def days(people, later: false)
    first = later ? whole_day : part(people)
    1 + ([people - first, 0].max / whole_day.to_f).ceil
  end

  # Why `people` don't fit, or nil. For a later day, only the limit counts.
  def problem(people, later: false)
    return if people <= (later ? max : left)

    "Up to #{count(people)} #{"person".pluralize(people)} would get this, and #{MAY_SEND} #{count(max)} emails in 24 hours." +
      ((people > max) ? "" : " It has #{count(left)} left now#{" for this one, because other campaigns are going out" if taken.positive?}.")
  end

  private

  def count(number) = number_with_delimiter(number)

  def sent
    return 0 unless @config.quota_checked_at&.after?(FRESH_FOR.ago)
    @config.quota_sent_last_24h.to_i
  end

  # What the campaigns going out now through the same account still need.
  def taken
    @taken ||= Campaign.being_sent.select { it.id != @campaign.id && it.ses_account_key == @campaign.ses_account_key }
      .sum(&:still_to_send_today)
  end
end
