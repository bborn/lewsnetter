# frozen_string_literal: true

require "test_helper"

module Account
  class SubscriberTimelineTest < ActiveSupport::TestCase
    setup do
      @team = create(:team)
      @subscriber = @team.subscribers.create!(
        email: "tl@example.com", external_id: "tl-1", subscribed: true
      )
      # Backdate signup so it doesn't race the test's relative-time
      # delivery + event timestamps (real subscribers exist long before
      # they receive their first campaign).
      @subscriber.update_columns(created_at: 1.year.ago)
    end

    test "empty subscriber returns a single signup entry" do
      entries = Account::SubscriberTimeline.new(subscriber: @subscriber).call

      assert_equal 1, entries.size
      assert_equal "signup", entries.first[:kind]
      assert_equal @subscriber.created_at.to_i, entries.first[:at].to_i
    end

    test "a delivery with opened_at and clicked_at expands to sent + opened + clicked" do
      campaign = make_campaign(subject: "Welcome aboard")
      now = Time.current
      Delivery.create!(
        campaign: campaign,
        subscriber: @subscriber,
        ses_message_id: "msg-1",
        sent_at: now - 10.minutes,
        delivered_at: now - 9.minutes,
        opened_at: now - 5.minutes,
        clicked_at: now - 4.minutes,
        last_clicked_url: "https://example.com/landing",
        status: "delivered"
      )

      kinds = Account::SubscriberTimeline.new(subscriber: @subscriber).call.map { |e| e[:kind] }

      # Newest first: clicked → opened → delivered → sent → signup
      assert_equal %w[clicked opened delivered campaign_sent signup], kinds
    end

    test "multiple campaigns are sorted newest first" do
      older = make_campaign(subject: "Older")
      newer = make_campaign(subject: "Newer")

      Delivery.create!(
        campaign: older, subscriber: @subscriber,
        ses_message_id: "msg-old", sent_at: 2.days.ago, status: "sent"
      )
      Delivery.create!(
        campaign: newer, subscriber: @subscriber,
        ses_message_id: "msg-new", sent_at: 1.hour.ago, status: "sent"
      )

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber).call
      sent_entries = entries.select { |e| e[:kind] == "campaign_sent" }

      assert_equal "Sent: Newer", sent_entries.first[:title]
      assert_equal "Sent: Older", sent_entries.last[:title]
    end

    test "custom events appear in the timeline mixed with delivery events" do
      campaign = make_campaign(subject: "Mixed")
      Delivery.create!(
        campaign: campaign, subscriber: @subscriber,
        ses_message_id: "msg-mix", sent_at: 3.hours.ago, status: "sent"
      )
      @subscriber.events.create!(
        team: @team, name: "viewed_pricing",
        occurred_at: 1.hour.ago, properties: {plan: "pro"}
      )

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber).call
      kinds = entries.map { |e| e[:kind] }

      assert_includes kinds, "custom_event"
      assert_includes kinds, "campaign_sent"
      # Custom event is more recent than the send, so it appears first.
      assert_equal "custom_event", entries.first[:kind]
      assert_equal "viewed_pricing", entries.first[:title]
    end

    test "respects the limit kwarg" do
      campaign = make_campaign(subject: "Limit")
      Delivery.create!(
        campaign: campaign, subscriber: @subscriber,
        ses_message_id: "msg-limit", sent_at: 1.hour.ago,
        opened_at: 50.minutes.ago, clicked_at: 40.minutes.ago, status: "delivered"
      )

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 2).call
      assert_equal 2, entries.size
      assert_empty Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 0).call
    end

    test "bounds delivery loading and keeps late activity on older mail" do
      now = Time.current
      opened_campaign = make_campaign(subject: "Opened email")
      opened = Delivery.create!(campaign: opened_campaign, subscriber: @subscriber,
        sent_at: now - 2.days, opened_at: now - 4.minutes)
      clicked = Delivery.create!(
        campaign: make_campaign(subject: "Clicked email"), subscriber: @subscriber,
        sent_at: now - 3.days, clicked_at: now - 1.minute,
        last_clicked_url: "https://example.com/landing"
      )
      legacy = Delivery.create!(
        campaign: make_campaign(subject: "Legacy email"), subscriber: @subscriber,
        complained_at: now - 3.minutes, bounced_at: now - 5.minutes,
        unsubscribed_at: now - 6.minutes, bounce_type: "Permanent", error_message: "Mailbox unavailable"
      )
      @subscriber.events.create!(team: @team, name: "viewed_pricing", occurred_at: now - 2.minutes)
      campaign_ids = Campaign.insert_all!(997.times.map { |index|
        {team_id: @team.id, subject: "Broadcast #{index}", body_markdown: "Hello", status: "sent"}
      }, returning: %w[id]).rows.flatten
      Delivery.insert_all!(campaign_ids.map { |id|
        {campaign_id: id, subscriber_id: @subscriber.id, sent_at: now - 1.hour}
      })

      limit = 6
      loaded = 0
      count_deliveries = ->(event) do
        loaded += event.payload[:record_count] if event.payload[:class_name] == "Delivery"
      end
      entries = ActiveSupport::Notifications.subscribed(count_deliveries, "instantiation.active_record") do
        Account::SubscriberTimeline.new(subscriber: @subscriber, limit: limit).call
      end

      assert_equal [
        ["clicked", clicked.id], ["custom_event", nil], ["complained", legacy.id],
        ["opened", opened.id], ["bounced", legacy.id], ["unsubscribed", legacy.id]
      ], entries.map { |entry| entry.values_at(:kind, :delivery_id) }
      assert_equal "https://example.com/landing", entries.first[:url]
      assert_equal Rails.application.routes.url_helpers.account_campaign_path(opened_campaign), entries[3][:url]
      assert_equal ["Bounced (Permanent): Legacy email", "Mailbox unavailable"], entries[4].values_at(:title, :subtitle)
      assert_operator loaded, :<=, limit
    end

    test "keeps delivery and activity order for tied timestamps" do
      tied_at = Time.current - 1.hour
      first = Delivery.create!(campaign: make_campaign(subject: "First"), subscriber: @subscriber,
        sent_at: tied_at, opened_at: tied_at)
      second = Delivery.create!(campaign: make_campaign(subject: "Second"), subscriber: @subscriber,
        sent_at: tied_at, clicked_at: tied_at + 1.minute)
      third = Delivery.create!(campaign: make_campaign(subject: "Third"), subscriber: @subscriber,
        opened_at: tied_at + 1.minute)

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 4).call

      assert_equal [
        ["clicked", second.id], ["opened", third.id], ["campaign_sent", first.id], ["opened", first.id]
      ], entries.map { |entry| entry.values_at(:kind, :delivery_id) }
      newest = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 1).call.fetch(0)
      assert_equal ["clicked", second.id], newest.values_at(:kind, :delivery_id)
    end

    test "keeps delivery order when many sends share a timestamp" do
      tied_at = Time.current - 1.hour
      deliveries = Array.new(50) do |index|
        Delivery.create!(campaign: make_campaign(subject: "Batch #{index}"), subscriber: @subscriber, sent_at: tied_at)
      end

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 20).call

      assert_equal deliveries.first(20).map(&:id), entries.map { |entry| entry[:delivery_id] }
    end

    test "the clicked entry shows the first human click's time and URL" do
      campaign = make_campaign(subject: "Links")
      t0 = Time.utc(2026, 11, 1, 9)
      delivery = Delivery.create!(
        campaign: campaign, subscriber: @subscriber, ses_message_id: "msg-click",
        sent_at: t0 - 1.hour, clicked_at: t0, last_clicked_url: "https://example.com/third",
        status: "delivered"
      )
      ClickEvent.create!(delivery: delivery, url: "https://example.com/first", clicked_at: t0, automated: true, automated_reason: ClickEvent::REASONS.first)
      ClickEvent.create!(delivery: delivery, url: "https://example.com/second", clicked_at: t0 + 1.hour)
      ClickEvent.create!(delivery: delivery, url: "https://example.com/third", clicked_at: t0 + 2.hours)

      clicked = Account::SubscriberTimeline.new(subscriber: @subscriber).call.find { |e| e[:kind] == "clicked" }

      assert_equal t0 + 1.hour, clicked[:at]
      assert_equal "https://example.com/second", clicked[:subtitle]
      assert_equal "https://example.com/second", clicked[:url]
    end

    test "the clicked entry falls back to the first click when every click was automated" do
      campaign = make_campaign(subject: "Scanned")
      t0 = Time.utc(2026, 11, 1, 9)
      delivery = Delivery.create!(
        campaign: campaign, subscriber: @subscriber, ses_message_id: "msg-scan",
        sent_at: t0 - 1.hour, clicked_at: t0, last_clicked_url: "https://example.com/b",
        status: "delivered"
      )
      ClickEvent.create!(delivery: delivery, url: "https://example.com/a", clicked_at: t0, automated: true, automated_reason: ClickEvent::REASONS.first)
      ClickEvent.create!(delivery: delivery, url: "https://example.com/b", clicked_at: t0 + 1.minute, automated: true, automated_reason: ClickEvent::REASONS.first)

      clicked = Account::SubscriberTimeline.new(subscriber: @subscriber).call.find { |e| e[:kind] == "clicked" }

      assert_equal t0, clicked[:at]
      assert_equal "https://example.com/a", clicked[:url]
    end

    test "limiting the timeline ranks deliveries by the click that is displayed" do
      time = 1.day.ago.change(usec: 0)
      delivery = Delivery.create!(campaign: make_campaign(subject: "Scanned then read"), subscriber: @subscriber,
        sent_at: time - 1.hour, clicked_at: time)
      ClickEvent.create!(delivery: delivery, clicked_at: time, automated: true)
      ClickEvent.create!(delivery: delivery, clicked_at: time + 2.hours, url: "https://example.com/read")
      ClickEvent.create!(delivery: delivery, clicked_at: time + 4.hours, url: "https://example.com/later")
      Delivery.create!(campaign: make_campaign(subject: "More recent send"), subscriber: @subscriber,
        sent_at: time + 1.hour)

      newest = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 1).call.fetch(0)

      assert_equal ["clicked", delivery.id, time + 2.hours, "https://example.com/read"], newest.values_at(:kind, :delivery_id, :at, :url)

      later_send = Delivery.create!(campaign: make_campaign(subject: "After the first human click"), subscriber: @subscriber,
        sent_at: time + 3.hours)
      newest = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 1).call.fetch(0)
      assert_equal ["campaign_sent", later_send.id], newest.values_at(:kind, :delivery_id)
    end

    test "a honeypot or a click without a raw click timestamp cannot displace a newer send" do
      time = 1.day.ago.change(usec: 0)
      legacy = Delivery.create!(campaign: make_campaign(subject: "Legacy click"), subscriber: @subscriber,
        clicked_at: time, last_clicked_url: "https://example.com/legacy")
      ClickEvent.create!(delivery: legacy, clicked_at: time + 3.hours, honeypot: true, automated: true)
      no_click = Delivery.create!(campaign: make_campaign(subject: "No raw click"), subscriber: @subscriber, sent_at: time)
      ClickEvent.create!(delivery: no_click, clicked_at: time + 2.hours)
      sent = Delivery.create!(campaign: make_campaign(subject: "New send"), subscriber: @subscriber, sent_at: time + 1.hour)

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber).call
      [1, 2, 3].each do |limit|
        assert_equal entries.first(limit), Account::SubscriberTimeline.new(subscriber: @subscriber, limit: limit).call
      end
      assert_equal [sent.id, legacy.id, no_click.id], entries.first(3).map { |entry| entry[:delivery_id] }
    end

    test "ranking an automated-only delivery uses its first non-honeypot event" do
      time = 1.day.ago.change(usec: 0)
      scanned = Delivery.create!(campaign: make_campaign(subject: "Scanned"), subscriber: @subscriber, clicked_at: time)
      ClickEvent.create!(delivery: scanned, clicked_at: time, honeypot: true, automated: true)
      ClickEvent.create!(delivery: scanned, clicked_at: time + 2.hours, automated: true, url: "https://example.com/first")
      Delivery.create!(campaign: make_campaign(subject: "Other send"), subscriber: @subscriber, sent_at: time + 1.hour)

      newest = Account::SubscriberTimeline.new(subscriber: @subscriber, limit: 1).call.fetch(0)

      assert_equal [scanned.id, time + 2.hours, "https://example.com/first"], newest.values_at(:delivery_id, :at, :url)
    end

    test "bounce produces a bounced entry with subtype" do
      campaign = make_campaign(subject: "Hard bounce")
      Delivery.create!(
        campaign: campaign, subscriber: @subscriber,
        ses_message_id: "msg-bounce", sent_at: 2.hours.ago,
        bounced_at: 1.hour.ago, bounce_subtype: "Permanent",
        error_message: "User unknown", status: "bounced"
      )

      entries = Account::SubscriberTimeline.new(subscriber: @subscriber).call
      bounced = entries.detect { |e| e[:kind] == "bounced" }

      assert_not_nil bounced
      assert_match(/Permanent/, bounced[:title])
      assert_equal "User unknown", bounced[:subtitle]
    end

    private

    def make_campaign(subject:)
      @team.campaigns.create!(
        subject: subject,
        status: "draft",
        body_markdown: "Hello"
      )
    end
  end
end
