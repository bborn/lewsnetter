# Per-recipient delivery record for a Campaign. Created at SES send time by
# SesSender, then enriched over the campaign's life by SNS event-publishing
# webhooks (Delivery / Bounce / Complaint) and, in Phase 2, by the open
# pixel + click-tracking routes.
#
# This is the source of truth for per-campaign engagement. Campaign.stats
# still exists (legacy + job-level progress), but reads should prefer
# aggregations over Delivery — see Mcp::Tools::Campaigns::Postmortem.
class Delivery < ApplicationRecord
  # 🚅 add concerns above.

  # `suppressed` is set by SesSender when an address is on the team's
  # Suppression list — the row exists for postmortem accounting, but SES
  # never saw the message. Distinct from `failed` so the postmortem can
  # show "didn't send by design" separately from "tried and broke."
  #
  # `skipped` is set by SendCampaignJob for a subscriber inside the team's
  # marketing send gap (see MarketingSendGap): never sent, by design.
  #
  # A row is `preparing` while SesSender builds the email and `sending` from
  # just before it goes to SES until SES answers. A worker that dies leaves it
  # there. `preparing` proves nothing was sent, so the next run starts over.
  # `sending` doesn't, so the next run marks it failed and unknown.
  STATUSES = %w[preparing sending sent delivered bounced complained failed suppressed skipped].freeze

  # Why a `failed` row failed. `refused`: not sent, usually because SES said no
  # to this email.
  # `not_rendered`: it couldn't be built. `unknown`: SES never said, so the
  # person may have it and is never mailed again. Nil on older rows.
  FAILURE_KINDS = %w[refused not_rendered unknown].freeze
  NOT_REACHED = "The send ended before this email could go out."
  INTERRUPTED = "The send was interrupted, so we can't tell whether this email went out."

  # SesSender puts the row's id on each email as a message tag. SES repeats it
  # in every event, which is how an event finds a row that never got its
  # message id.
  SES_TAG = "delivery"
  # Longer than the AWS library waits for an answer.
  HANDING_OVER = 90.seconds

  # A person's opens and clicks, as opposed to software's (see OpenEvent and
  # ClickEvent). A person who clicked has opened the email too, whatever the
  # pixel says.
  PERSON_OPENS = "FROM open_events WHERE open_events.delivery_id = deliveries.id AND NOT open_events.automated"
  PERSON_CLICKS = "FROM click_events WHERE click_events.delivery_id = deliveries.id AND NOT click_events.automated AND NOT click_events.honeypot"
  PERSON_CLICKED_AT = "(SELECT MIN(clicked_at) #{PERSON_CLICKS})"
  PERSON_OPENED_AT = <<~SQL.squish
    MIN(
      COALESCE((SELECT MIN(opened_at) #{PERSON_OPENS}), #{PERSON_CLICKED_AT}),
      COALESCE(#{PERSON_CLICKED_AT}, (SELECT MIN(opened_at) #{PERSON_OPENS}))
    )
  SQL
  private_constant :PERSON_OPENS, :PERSON_CLICKS

  # Only there on rows from `with_engagement`.
  attribute :person_opened_at, :datetime
  attribute :person_clicked_at, :datetime
  attribute :person_clicks, :integer
  attribute :person_last_url, :string
  attribute :software_opened_at, :datetime
  attribute :software_clicked_at, :datetime
  # 🚅 add attribute accessors above.

  belongs_to :campaign
  belongs_to :subscriber
  # Set for sequence emails (the campaign is then the step's hidden backing
  # campaign). Lets per-step stats query deliveries directly.
  belongs_to :sequence_step, optional: true
  # 🚅 add belongs_to associations above.

  # Per-hit tracking rows (one per click / pixel fetch) with the human vs
  # automated classification. The clicked_at / click_count / opened_at
  # columns above stay as raw counters; see ClickEvent / OpenEvent.
  has_many :click_events, dependent: :delete_all
  has_many :open_events, dependent: :delete_all
  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  # Scopes are "fact-based" — they trust the timestamp columns instead of
  # status, because a row can have e.g. been delivered AND then bounced
  # later (rare but possible — SES will emit both events). Status reflects
  # the *latest* terminal state; the timestamps preserve the history.
  scope :sent, -> { where.not(ses_message_id: nil) }
  scope :delivered, -> { where.not(delivered_at: nil) }
  scope :opened, -> { where.not(opened_at: nil) }
  scope :clicked, -> { where.not(clicked_at: nil) }
  # What a campaign's numbers, recipient tabs, chart and download go by.
  # `by_software`: software did, and no person is known to have.
  scope :opened_by_person, -> { where("EXISTS (SELECT 1 #{PERSON_OPENS}) OR EXISTS (SELECT 1 #{PERSON_CLICKS})") }
  scope :clicked_by_person, -> { where("EXISTS (SELECT 1 #{PERSON_CLICKS})") }
  scope :opened_by_software, -> {
    where("EXISTS (SELECT 1 FROM open_events WHERE open_events.delivery_id = deliveries.id)")
      .where("NOT EXISTS (SELECT 1 #{PERSON_OPENS}) AND NOT EXISTS (SELECT 1 #{PERSON_CLICKS})")
  }
  scope :clicked_by_software, -> {
    where("EXISTS (SELECT 1 FROM click_events WHERE click_events.delivery_id = deliveries.id)")
      .where("NOT EXISTS (SELECT 1 #{PERSON_CLICKS})")
  }
  scope :with_engagement, -> {
    select("deliveries.*",
      "#{PERSON_OPENED_AT} AS person_opened_at",
      "#{PERSON_CLICKED_AT} AS person_clicked_at",
      "(SELECT COUNT(*) #{PERSON_CLICKS}) AS person_clicks",
      "(SELECT url #{PERSON_CLICKS} ORDER BY clicked_at DESC, id DESC LIMIT 1) AS person_last_url",
      "(SELECT MIN(opened_at) FROM open_events WHERE open_events.delivery_id = deliveries.id AND open_events.automated) AS software_opened_at",
      "(SELECT MIN(clicked_at) FROM click_events WHERE click_events.delivery_id = deliveries.id AND click_events.automated) AS software_clicked_at")
  }
  scope :bounced, -> { where.not(bounced_at: nil).or(where(status: "bounced")) }
  scope :complained, -> { where.not(complained_at: nil).or(where(status: "complained")) }
  scope :unsubscribed, -> { where.not(unsubscribed_at: nil) }
  scope :failed, -> { where(status: "failed") }
  scope :unconfirmed, -> { failed.where(failure_kind: "unknown") }
  scope :preparing, -> { where(status: "preparing") }
  scope :in_progress, -> { where(status: %w[preparing sending]) }
  # The person got the email or may have it, so it must not be sent again. The
  # rest are rows that prove nothing went out, and older failures, which never
  # said why.
  scope :may_have_arrived, -> { where.not(status: %w[preparing suppressed skipped failed]).or(unconfirmed) }
  scope :skipped, -> { where(status: "skipped") }
  scope :suppressed, -> { where(status: "suppressed") }
  # 🚅 add scopes above.

  validates :status, presence: true, inclusion: {in: STATUSES}
  validates :failure_kind, inclusion: {in: FAILURE_KINDS}, allow_nil: true
  # campaign + subscriber presence is enforced by the belongs_to defaults.
  # 🚅 add validations above.

  before_validation :tag_sequence_step, on: :create
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # Clears up what a dead run left behind in these rows. Only call this once
  # that run can't be sending any more. Returns how many people may have been
  # mailed.
  def self.settle_interrupted!
    preparing.delete_all
    where(status: "sending").update_all(status: "failed", failure_kind: "unknown",
      error_message: INTERRUPTED, updated_at: Time.current)
  end

  # For people a finished campaign never got to: nothing mails them any more.
  def self.close_unsent!
    update_all(status: "failed", failure_kind: "refused", error_message: NOT_REACHED, updated_at: Time.current)
  end

  # Takes the row from `preparing` to `sending`. False when another run has
  # dealt with it since, and then this one must not send.
  def start_sending!
    won = self.class.where(id: id).preparing.update_all(status: "sending", updated_at: Time.current)
    won == 1
  end

  # SES said it didn't take the email, and we'll try again.
  def back_to_preparing!
    won = self.class.where(id: id, status: "sending").update_all(status: "preparing", updated_at: Time.current)
    won == 1
  end

  # SES never answered for this email, but an event about it proves it was
  # accepted. Returns :confirmed when the row now has the message id (or had
  # it), and :handing_over when SesSender may still be waiting for the answer,
  # and then this changes nothing. Nil for any other row.
  def confirm_sent!(message_id)
    with_lock do
      if ses_message_id.present?
        (ses_message_id == message_id) ? :confirmed : nil
      elsif status == "sending" && updated_at > HANDING_OVER.ago
        :handing_over
      elsif status == "sending" || unconfirmed?
        update!(ses_message_id: message_id, status: "sent", sent_at: created_at, failure_kind: nil, error_message: nil)
        note_contact!
        :confirmed
      end
    end
  end

  # What SES answered. A row that has a message id got it from an SES event,
  # which knows more, and stays as it is.
  def save_answer!(attributes)
    self.class.where(id: id, ses_message_id: nil).update_all(attributes.merge(updated_at: Time.current))
  end

  def unconfirmed? = failed? && failure_kind == "unknown"

  def opened?
    opened_at.present?
  end

  # clicked_at is set by any hit on a link, a scanner's too. A click with no
  # events is from before they were kept, and counts as a person's.
  def clicked_by_person?
    clicked? && (click_events.empty? || click_events.any? { !it.automated? && !it.honeypot? })
  end

  # When software opened or clicked and no person is known to have. For rows
  # from `with_engagement`.
  def only_software_opened_at = (software_opened_at unless person_opened_at)
  def only_software_clicked_at = (software_clicked_at unless person_clicked_at)

  def clicked?
    clicked_at.present?
  end

  def bounced?
    bounced_at.present? || status == "bounced"
  end

  def complained?
    complained_at.present? || status == "complained"
  end

  def delivered?
    delivered_at.present? || status == "delivered"
  end

  def failed?
    status == "failed"
  end

  # SES reports an out-of-office answer as a soft bounce. It means the email
  # arrived, and SES leaves it out of the account's bounce rate too.
  # https://docs.aws.amazon.com/ses/latest/dg/notification-contents.html#bounce-types
  def self.automatic_reply?(bounce_type, bounce_subtype) = bounce_type == "Transient" && bounce_subtype == "AutoReply"

  # Signed token used by the open-pixel + click-redirect routes to look this
  # delivery row up without exposing the integer primary key. The payload is
  # just `id` for the open pixel; for clicks we sign a hash with both the
  # delivery id and the destination URL via `.signed_click_token`.
  #
  # Both purposes use Rails' MessageVerifier rather than a SGID because:
  #   - we want a tight, opaque-looking URL component (SGIDs encode the model
  #     name + signs it, longer)
  #   - we don't need GlobalID-style polymorphic lookup; this is delivery-only
  def tracking_token
    Rails.application.message_verifier(:delivery_open).generate(id)
  end

  def self.find_by_tracking_token(token, purpose: :delivery_open)
    id = Rails.application.message_verifier(purpose).verify(token)
    find_by(id: id)
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    nil
  end

  # Builds a click-tracking token that round-trips the destination URL. The
  # URL is signed alongside the delivery id so the click redirect controller
  # can trust the URL without consulting a database lookup table — this also
  # closes the open-redirect hole (an attacker would need our signing secret
  # to redirect to an arbitrary URL).
  #
  # `honeypot: true` builds the token for the invisible honeypot link
  # CampaignRenderer adds to every email. No person can reach that link, so
  # a hit on it marks the delivery's surrounding clicks as machine traffic.
  def signed_click_token(url:, honeypot: false)
    payload = {delivery_id: id, url: url}
    payload[:honeypot] = true if honeypot
    Rails.application.message_verifier(:delivery_click).generate(payload)
  end

  def mark_delivered!(at: Time.current)
    with_lock do
      self.delivered_at ||= at
      self.status = "delivered" if status == "sent"
      save! if changed?
    end
  end

  def mark_bounced!(type:, subtype:, at: Time.current)
    update!(status: "bounced", bounced_at: bounced_at || at, bounce_type: type, bounce_subtype: subtype)
  end

  def mark_complained!(at: Time.current)
    update!(status: "complained", complained_at: complained_at || at)
  end

  def mark_rejected!(reason:)
    update!(status: "failed", failure_kind: "refused", error_message: "rejected: #{reason}")
  end

  # 🚅 add methods above.

  private

  # What the send does for everyone SES took. It may have done so for this
  # person too, if only the row couldn't be saved.
  def note_contact!
    Subscriber.where(id: subscriber_id).where("last_contacted_at IS NULL OR last_contacted_at < ?", created_at)
      .update_all(["last_contacted_at = ?, times_contacted = COALESCE(times_contacted, 0) + 1", created_at])
    subscriber.add_tag!(sequence_step.sent_tag) if sequence_step&.sent_tag
  end

  def tag_sequence_step
    return if sequence_step_id.present? || campaign.nil?
    self.sequence_step = campaign.sequence_step if campaign.status == "sequence"
  end
end
