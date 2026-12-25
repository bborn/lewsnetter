# frozen_string_literal: true

module Account
  # Unified, time-ordered audit trail for a single subscriber. Answers the
  # power-user question "what did this person receive, did they engage, why
  # are they unsubscribed?" by fanning out across Delivery timestamp columns
  # and custom Event rows, then sorting newest first.
  #
  # Each Delivery can contribute up to 7 entries (sent / delivered / opened /
  # clicked / bounced / complained / unsubscribed) because the Delivery model
  # treats those timestamps as the source of truth — a row can legitimately
  # have both `delivered_at` and `bounced_at` set, and we want both events to
  # appear on the timeline rather than collapsing to a single "latest state".
  #
  # The caller (the show page) is the only consumer today; if more surfaces
  # need this list we can promote the entry shape to a Struct.
  class SubscriberTimeline
    DEFAULT_LIMIT = 100

    # SQLite's scalar MAX returns NULL if any of its arguments are NULL.
    # Rank clicks by the same first human (or first automated) link as first_clicks.
    LATEST_DELIVERY_ACTIVITY = Arel.sql(<<~SQL.squish)
      MAX(
        COALESCE(deliveries.sent_at, ''),
        COALESCE(deliveries.delivered_at, ''),
        COALESCE(deliveries.opened_at, ''),
        COALESCE(
          CASE WHEN deliveries.clicked_at IS NOT NULL THEN (
            SELECT click_events.clicked_at FROM click_events
            WHERE click_events.delivery_id = deliveries.id AND click_events.honeypot = 0
            ORDER BY click_events.automated, click_events.clicked_at, click_events.id
            LIMIT 1
          ) END,
          deliveries.clicked_at, ''
        ),
        COALESCE(deliveries.bounced_at, ''),
        COALESCE(deliveries.complained_at, ''),
        COALESCE(deliveries.unsubscribed_at, '')
      )
    SQL
    private_constant :LATEST_DELIVERY_ACTIVITY

    # Display kinds — also the values returned in the `:kind` field of each
    # entry. The view uses these to style dot colors / labels.
    KINDS = %w[
      signup
      campaign_sent
      delivered
      opened
      clicked
      bounced
      complained
      unsubscribed
      custom_event
    ].freeze

    def initialize(subscriber:, limit: DEFAULT_LIMIT)
      @subscriber = subscriber
      @limit = limit
    end

    # Merge the bounded sources and keep their original order at equal times.
    def call
      entries = []
      entries.concat(signup_entries)
      entries.concat(delivery_entries)
      entries.concat(event_entries)

      entries
        .sort_by.with_index { |entry, index| [-entry[:at].to_f, index] }
        .first(@limit)
    end

    private

    attr_reader :subscriber, :limit

    def signup_entries
      return [] unless subscriber.created_at

      [{
        at: subscriber.created_at,
        kind: "signup",
        title: "Subscriber added",
        subtitle: subscriber.email.presence,
        url: nil,
        delivery_id: nil
      }]
    end

    # Any omitted delivery with activity has at least limit deliveries ahead
    # of it, each contributing an entry that ranks ahead of its latest one.
    def delivery_entries
      deliveries = subscriber.deliveries
        .order(LATEST_DELIVERY_ACTIVITY.desc, :id)
        .limit(limit)
        .includes(:campaign)
      clicks = first_clicks(deliveries)
      deliveries.sort_by(&:id).flat_map { |delivery| entries_for_delivery(delivery, clicks[delivery.id]) }
    end

    # The click each delivery's "clicked" entry stands for: its first human
    # click, or its first click when every click was automated (link
    # scanners usually hit first). Honeypot links aren't real clicks.
    def first_clicks(deliveries)
      ids = deliveries.select(&:clicked_at).map(&:id)
      return {} if ids.empty?

      ClickEvent.links.where(delivery_id: ids)
        .order(:clicked_at, :id)
        .select(:id, :delivery_id, :url, :clicked_at, :automated)
        .group_by(&:delivery_id)
        .transform_values { |events| events.find { |event| !event.automated } || events.first }
    end

    def entries_for_delivery(delivery, click = nil)
      campaign = delivery.campaign
      subject = campaign&.subject.presence || "Untitled campaign"
      campaign_url = campaign ? Rails.application.routes.url_helpers.account_campaign_path(campaign) : nil
      delivery_id = delivery.id

      rows = []

      if delivery.sent_at
        rows << {
          at: delivery.sent_at,
          kind: "campaign_sent",
          title: "Sent: #{subject}",
          subtitle: campaign ? "Campaign ##{campaign.id}" : nil,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.delivered_at
        rows << {
          at: delivery.delivered_at,
          kind: "delivered",
          title: "Delivered: #{subject}",
          subtitle: nil,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.opened_at
        rows << {
          at: delivery.opened_at,
          kind: "opened",
          title: "Opened: #{subject}",
          subtitle: nil,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.clicked_at
        # Deliveries without ClickEvent rows only have the first click's time
        # and the latest click's URL.
        clicked_url = click ? click.url.presence : delivery.last_clicked_url.presence
        rows << {
          at: click&.clicked_at || delivery.clicked_at,
          kind: "clicked",
          title: "Clicked: #{subject}",
          subtitle: clicked_url,
          url: ClickEvent.linkable_url?(clicked_url) ? clicked_url : campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.bounced_at
        bounce_detail = delivery.bounce_subtype.presence || delivery.bounce_type
        bounce_label = bounce_detail.present? ? "Bounced (#{bounce_detail}): #{subject}" : "Bounced: #{subject}"
        rows << {
          at: delivery.bounced_at,
          kind: "bounced",
          title: bounce_label,
          subtitle: delivery.error_message.presence,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.complained_at
        rows << {
          at: delivery.complained_at,
          kind: "complained",
          title: "Complained: #{subject}",
          subtitle: nil,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      if delivery.unsubscribed_at
        rows << {
          at: delivery.unsubscribed_at,
          kind: "unsubscribed",
          title: "Unsubscribed via: #{subject}",
          subtitle: nil,
          url: campaign_url,
          delivery_id: delivery_id
        }
      end

      rows
    end

    def event_entries
      subscriber.events.order(occurred_at: :desc).limit(limit).map do |event|
        properties_peek = event.properties.present? ? event.properties.to_json.truncate(120) : nil

        {
          at: event.occurred_at,
          kind: "custom_event",
          title: event.name.to_s,
          subtitle: properties_peek,
          url: safe_event_url(event),
          delivery_id: nil
        }
      end
    end

    # Guard against routing errors in environments where the polymorphic
    # account_event_path isn't reachable (e.g. tests without host config).
    def safe_event_url(event)
      Rails.application.routes.url_helpers.account_event_path(event)
    rescue
      nil
    end
  end
end
