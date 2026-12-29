# Whether we may email someone, in one word, and since when. The strongest
# reason not to wins. The suppression list counts too, because nobody on it
# gets campaigns, whatever the subscriber's own row says.
module Subscribers::MailStatus
  BY_REASON = {
    "complaint" => "complained",
    "hard_bounce" => "bounced", "repeated_soft_bounce" => "bounced",
    "manual" => "unsubscribed", "gdpr_request" => "unsubscribed", "not_requested" => "unsubscribed"
  }.freeze

  # `reason` and `suppressed_at` are the address's suppression, if it has one.
  # The date is nil when nobody knows it, and for "subscribed".
  def self.of(subscribed:, unsubscribed_at:, bounced_at:, complained_at:, reason: nil, suppressed_at: nil)
    since = {
      "complained" => complained_at,
      "bounced" => bounced_at,
      "unsubscribed" => (unsubscribed_at unless subscribed)
    }
    suppressed = BY_REASON.fetch(reason) if reason
    since.each do |status, at|
      return [status, at || suppressed_at] if status == suppressed
      return [status, at] if at || (status == "unsubscribed" && !subscribed)
    end
    ["subscribed", nil]
  end
end
