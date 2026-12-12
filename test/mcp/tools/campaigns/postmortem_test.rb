# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Campaigns
      class PostmortemTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @campaign = @team.campaigns.create!(
            subject: "Sent Campaign",
            status: "sent",
            body_markdown: "Hello",
            sent_at: 1.day.ago
          )
        end

        # Convenience: each delivery needs a unique subscriber + unique
        # ses_message_id, so we mint both fresh per call.
        def make_delivery(**attrs)
          subscriber = @team.subscribers.create!(
            email: "sub-#{SecureRandom.hex(4)}@example.com",
            external_id: "ext-#{SecureRandom.hex(4)}",
            subscribed: true
          )
          Delivery.create!(
            {
              campaign: @campaign,
              subscriber: subscriber,
              ses_message_id: "msg-#{SecureRandom.hex(4)}",
              sent_at: Time.current,
              status: "sent"
            }.merge(attrs)
          )
        end

        test "returns stats hash with all eight counters" do
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert result.key?(:stats)
          %i[sent delivered opened clicked bounced complained unsubscribed failed].each do |key|
            assert result[:stats].key?(key), "missing key #{key}"
          end
        end

        test "counts sent rows from deliveries with a ses_message_id" do
          3.times { make_delivery }
          make_delivery(ses_message_id: nil, status: "failed", sent_at: nil, error_message: "x")

          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 3, result[:stats][:sent]
          assert_equal 1, result[:stats][:failed]
        end

        test "counts delivered, bounced, complained from the right timestamp columns" do
          make_delivery(delivered_at: Time.current, status: "delivered")
          make_delivery(delivered_at: Time.current, status: "delivered")
          make_delivery(bounced_at: Time.current, status: "bounced", bounce_subtype: "Permanent")
          make_delivery(complained_at: Time.current, status: "complained")
          # sent-only baseline
          make_delivery

          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 5, result[:stats][:sent]
          assert_equal 2, result[:stats][:delivered]
          assert_equal 1, result[:stats][:bounced]
          assert_equal 1, result[:stats][:complained]
        end

        test "opened, clicked, unsubscribed are 0 with no tracking events" do
          3.times { make_delivery }
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 0, result[:stats][:opened]
          assert_equal 0, result[:stats][:clicked]
          assert_equal 0, result[:stats][:unsubscribed]
        end

        test "campaign with no deliveries returns all zeros" do
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 0, result[:stats][:sent]
          assert_equal 0, result[:stats][:delivered]
          assert_equal 0, result[:stats][:bounced]
          assert_equal 0, result[:stats][:complained]
          assert_equal 0, result[:stats][:failed]
        end

        test "opened and clicked are human counts; scanner traffic is reported separately" do
          scanned = make_delivery(delivered_at: 2.hours.ago, clicked_at: 2.hours.ago, click_count: 1,
            last_clicked_url: "https://example.com/x")
          scanned.click_events.create!(url: "https://example.com/x", clicked_at: 2.hours.ago,
            automated: true, automated_reason: "too_fast")
          reader = make_delivery(delivered_at: 2.hours.ago, clicked_at: 1.hour.ago, click_count: 1,
            last_clicked_url: "https://example.com/x")
          reader.click_events.create!(url: "https://example.com/x", clicked_at: 1.hour.ago, user_agent: "Firefox")

          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 1, result[:stats][:clicked]
          assert_equal 1, result[:stats][:clicked_automated]
          assert_equal 2, result[:stats][:clicked_raw]
          assert_equal [{url: "https://example.com/x", clicks: 1, unique_clicks: 1, automated_clicks: 1}],
            result[:top_links]
        end

        test "reports suppressed recipients without counting them as sent or failed" do
          make_delivery
          make_delivery(ses_message_id: nil, sent_at: nil, status: "suppressed")

          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal 1, result[:stats][:suppressed]
          assert_equal 1, result[:stats][:sent]
          assert_equal 0, result[:stats][:failed]
        end

        test "returns analyzed_at as ISO8601 string" do
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_match(/\d{4}-\d{2}-\d{2}T/, result[:analyzed_at])
        end

        test "returns top_links array" do
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert result.key?(:top_links)
          assert result[:top_links].is_a?(Array)
        end

        test "plain-text campaign reports engagement as not tracked instead of zero" do
          @campaign.update_column(:plain_text_only, true)
          make_delivery(delivered_at: Time.current, status: "delivered")
          make_delivery(bounced_at: Time.current, status: "bounced", bounce_subtype: "Permanent")

          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)

          assert_equal false, result[:engagement_tracked]
          %i[opened opened_automated opened_raw clicked clicks_total clicked_automated
            clicked_raw clicks_total_raw].each do |key|
            assert_not result[:stats].key?(key), "#{key} should be omitted for plain-text"
          end
          assert_equal 2, result[:stats][:sent]
          assert_equal 1, result[:stats][:delivered]
          assert_equal 1, result[:stats][:bounced]
          assert_equal 0, result[:stats][:unsubscribed]
        end

        test "HTML campaign keeps measured zero engagement and is marked tracked" do
          make_delivery
          result = Postmortem.new.invoke(arguments: {"id" => @campaign.id}, context: @ctx)
          assert_equal true, result[:engagement_tracked]
          assert_equal 0, result[:stats][:opened]
          assert_equal 0, result[:stats][:clicked]
        end

        test "raises RecordNotFound for campaign on another team" do
          other_team = create(:team)
          other = other_team.campaigns.create!(subject: "Other", status: "sent", body_markdown: "body")
          assert_raises(ActiveRecord::RecordNotFound) do
            Postmortem.new.invoke(arguments: {"id" => other.id}, context: @ctx)
          end
        end
      end
    end
  end
end
