# The team's minimum time between two marketing emails to one subscriber
# (teams.marketing_send_gap_hours). Campaigns and non-transactional sequence
# steps both count; transactional sequences neither wait nor count.
#
# The clock is subscribers.last_marketing_sent_at. A sender takes the slot
# before it sends: claim stamps the column in one conditional UPDATE per
# subscriber, so of two senders racing for the same person (a campaign batch
# and a sequence step, or two sequences) only one wins. If the email then
# doesn't go out, release puts the old value back.
#
# The column is stamped even when the team has no gap set, so turning the
# gap on later is measured from real history.
class MarketingSendGap
  Claim = Struct.new(:at, :campaign_id, :claimed_ids, :previous, keyword_init: true) do
    def claimed?(id) = claimed_ids.include?(id)
  end

  attr_reader :team

  def initialize(team)
    @team = team
  end

  def gap
    hours = team.marketing_send_gap_hours.to_i
    hours.positive? ? hours.hours : nil
  end

  def enabled? = !gap.nil?

  # When this subscriber may next get a marketing email, or nil if now is
  # fine. Read-only: a sender still has to claim before it sends.
  def next_allowed_at(subscriber_id, at: Time.current)
    return nil unless enabled?
    last = Subscriber.where(id: subscriber_id).pick(:last_marketing_sent_at)
    return nil if last.nil?
    allowed = last + gap
    (allowed > at) ? allowed : nil
  end

  # Stamps last_marketing_sent_at = at for every subscriber whose last
  # marketing email is at least the gap ago. With no gap, everyone is
  # claimed. Returns a Claim listing who may be sent to.
  #
  # A campaign claim also records the campaign in last_marketing_campaign_id,
  # and a stamp that campaign already holds counts as free: a worker killed
  # mid-batch never released it, and the resume needs it back. Callers only
  # pass subscribers with no Delivery for the campaign. A sequence claim
  # (no campaign) clears the column.
  def claim(subscriber_ids, at: Time.current, campaign: nil)
    # The column keeps microseconds; release matches on this exact value.
    at = at.floor(6)
    ids = Array(subscriber_ids).uniq
    previous = Subscriber.where(id: ids)
      .pluck(:id, :last_marketing_sent_at, :last_marketing_campaign_id)
      .to_h { |id, sent_at, campaign_id| [id, [sent_at, campaign_id]] }
    stamp = {last_marketing_sent_at: at, last_marketing_campaign_id: campaign&.id}

    unless enabled?
      Subscriber.where(id: ids).update_all(stamp)
      return Claim.new(at: at, campaign_id: campaign&.id, claimed_ids: ids.to_set, previous: previous)
    end

    cutoff = at - gap
    free = "last_marketing_sent_at IS NULL OR last_marketing_sent_at <= :cutoff"
    free += " OR last_marketing_campaign_id = :campaign_id" if campaign
    claimed = previous.filter_map do |id, (last, holder)|
      next if last && last > cutoff && !(campaign && holder == campaign.id)
      won = Subscriber.where(id: id)
        .where(free, cutoff: cutoff, campaign_id: campaign&.id)
        .update_all(stamp)
      id if won == 1
    end
    Claim.new(at: at, campaign_id: campaign&.id, claimed_ids: claimed.to_set, previous: previous)
  end

  # Gives the slot back for subscribers who were claimed but not mailed
  # (failed, suppressed, already delivered). Leaves the row alone if another
  # send has stamped it since.
  #
  # A stamp this campaign already held is a claim its killed run left, with no
  # email behind it, so it is cleared instead of put back. Not so with
  # already_delivered: there another run of the campaign did reach them.
  def release(claim, subscriber_ids, already_delivered: false)
    Array(subscriber_ids).each do |id|
      next unless claim.claimed?(id)
      sent_at, campaign_id = claim.previous[id]
      if campaign_id && campaign_id == claim.campaign_id && !already_delivered
        sent_at = campaign_id = nil
      end
      Subscriber.where(id: id, last_marketing_sent_at: claim.at)
        .update_all(last_marketing_sent_at: sent_at, last_marketing_campaign_id: campaign_id)
    end
  end
end
