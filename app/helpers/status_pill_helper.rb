module StatusPillHelper
  # Renders a colored badge for a status string.
  #
  #   status_pill("draft")              # => <span class="badge badge-neutral">draft</span>
  #   status_pill("sent", label: "Sent on Mar 12")
  #
  # Used by:
  #   - Campaign show + index (draft/scheduled/sending/sent/failed)
  #   - Sender address show + index (verified/pending/not_in_ses/failed)
  #
  # Unknown statuses fall back to the neutral color. Label defaults to the
  # status humanized.
  STATUS_COLORS = {
    # Campaign statuses
    "draft" => "neutral",
    "scheduled" => "info",
    "sending" => "warn",
    "sent" => "success",
    "failed" => "error",
    # Sign-up form statuses, with draft
    "published" => "success",
    "closed" => "warn",
    # Subscribers::Import statuses
    "processing" => "warn",
    "completed" => "success",
    # Sender address SES statuses (reused via this helper by the
    # sender_addresses implementer).
    "verified" => "success",
    "domain_verified" => "success",
    "success" => "success",
    "pending" => "warn",
    "temporary_failure" => "warn",
    "not_started" => "neutral",
    "not_in_ses" => "neutral",
    "unconfigured" => "neutral",
    "unknown" => "neutral",
    "error" => "error",
    "verification_failed" => "error"
  }.freeze

  # Humane labels for SES-derived sender_address.ses_status values. The
  # Sender Addresses index column maps the enum-leaky raw value through this
  # table to phrasing a non-engineer would actually read.
  SENDER_ADDRESS_STATUS_LABELS = {
    "verified" => "Verified",
    "success" => "Verified",
    "domain_verified" => "Verified (via domain)",
    "pending" => "Pending verification",
    "temporary_failure" => "Temporary failure — re-check soon",
    "not_started" => "Not yet checked",
    "not_in_ses" => "Not added to SES",
    "error" => "Verification error",
    "verification_failed" => "Verification failed",
    "failed" => "Verification failed",
    "unconfigured" => "SES not configured",
    "unknown" => "Unknown"
  }.freeze

  def status_pill(status, label: nil)
    status_str = status.to_s
    color = STATUS_COLORS[status_str] || "neutral"
    display = label || status_str.humanize
    content_tag(:span, display, class: "badge badge-#{color}")
  end

  # A scheduled campaign whose time has come is starting, or waiting for the
  # ones that are going out now. One that is spread over several days is
  # "failed" between two parts, but nothing went wrong.
  def campaign_status_pill(campaign)
    return status_pill("sending", label: "In parts") if campaign.between_parts?
    return status_pill(campaign.status) unless campaign.send_due?
    status_pill(campaign.status, label: campaign.waiting_for_room? ? "Waiting" : "Starting")
  end

  # Convenience: render a status pill for a SenderAddress using the humane
  # ses_status labels. Falls back to "Unknown" when the column is blank.
  def sender_address_status_pill(sender_address)
    raw = sender_address.ses_status.to_s
    raw = "unknown" if raw.blank?
    label = SENDER_ADDRESS_STATUS_LABELS.fetch(raw, raw.humanize)
    status_pill(raw, label: label)
  end

  # Render a subscription-state pill for a Subscriber. Three states:
  #   subscribed (and never bounced)   → green   "Subscribed"
  #   subscribed=false (opted out)     → neutral "Unsubscribed"
  #   bounced_at set                   → rose    "Bounced"
  # Used in the subscribers index row and the subscriber show "Subscribed"
  # attribute, replacing the bare "Yes/No" rendering.
  def subscribed_pill(subscriber)
    if subscriber.bounced_at.present?
      status_pill("failed", label: "Bounced")
    elsif subscriber.subscribed
      status_pill("success", label: "Subscribed")
    else
      status_pill("draft", label: "Unsubscribed")
    end
  end

  # Render a per-recipient delivery state pill for the campaign recipient
  # drill-down table. The Delivery row has multiple overlapping signals
  # (sent, delivered, opened, clicked, bounced, complained, unsubscribed)
  # — we pick the most informative single label by priority so the column
  # reads at a glance:
  #
  #   bounced > complained > unsubscribed > clicked > opened > delivered > sent > failed
  #
  # Opened and clicked are a person's, so the row comes from
  # `Delivery.with_engagement`.
  #
  # The "winning" state determines both the label and the colour.
  def delivery_state_pill(delivery)
    if delivery.bounced_at.present? || delivery.status == "bounced"
      status_pill("failed", label: "Bounced")
    elsif delivery.complained_at.present? || delivery.status == "complained"
      status_pill("failed", label: "Complained")
    elsif delivery.unsubscribed_at.present?
      status_pill("draft", label: "Unsubscribed")
    elsif delivery.person_clicked_at
      status_pill("success", label: "Clicked")
    elsif delivery.person_opened_at
      status_pill("success", label: "Opened")
    elsif delivery.delivered_at.present? || delivery.status == "delivered"
      status_pill("info", label: "Delivered")
    elsif delivery.unconfirmed?
      status_pill("neutral", label: "Not confirmed")
    elsif delivery.status == "failed"
      status_pill("failed", label: "Failed")
    elsif delivery.ses_message_id.present?
      status_pill("neutral", label: "Sent")
    else
      status_pill("neutral", label: delivery.status.to_s.humanize.presence || "—")
    end
  end
end
