# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Sequences
      class StatsTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @team.update!(sequences_enabled: true)
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @sequence = create(:sequence, :live, team: @team)
          template = create(:email_template, team: @team)
          @step1 = create(:sequence_step, sequence: @sequence, subject: "Hello", email_template: template)
          @step2 = create(:sequence_step, sequence: @sequence, delay_minutes: 1440)
        end

        test "returns a per-step funnel from real deliveries and enrollments" do
          a = create(:subscriber, team: @team)
          b = create(:subscriber, team: @team)
          @sequence.enroll!(a).update!(current_step: 1)
          @sequence.enroll!(b).exit!("unsubscribed")
          opened = Delivery.create!(campaign: @step1.campaign, subscriber: a, ses_message_id: "m-a",
            sent_at: 1.hour.ago)
          OpenEvent.record!(delivery: opened, ip: "203.0.113.9", http_method: "GET",
            user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 Version/17.5 Safari/605.1.15")
          Delivery.create!(campaign: @step1.campaign, subscriber: b, ses_message_id: "m-b",
            sent_at: Time.current)

          result = Stats.new.invoke(arguments: {"id" => @sequence.id}, context: @ctx)
          assert_equal({"active" => 1, "completed" => 0, "exited" => 1, "suppressed" => 0}, result[:enrollments])
          assert_equal({"unsubscribed" => 1}, result[:exit_reasons])

          first, second = result[:steps]
          assert_equal @step1.id, first[:id]
          assert_equal "Hello", first[:subject]
          assert_equal 1, first[:position]
          assert_equal 2, first[:sent]
          assert_equal 1, first[:opened]
          assert_equal 0, first[:clicked], "an HTML step keeps a measured zero"
          assert_equal true, first[:engagement_tracked]
          assert_equal 0, first[:waiting]
          assert_equal 1, second[:waiting]
          assert_equal 0, second[:sent]
          assert_equal 1440, second[:delay_minutes]
        end

        test "a plain-text step reports engagement as not tracked and leaves out opens and clicks" do
          sub = create(:subscriber, team: @team)
          Delivery.create!(campaign: @step2.campaign, subscriber: sub, ses_message_id: "m-p", sent_at: Time.current)
          second = Stats.new.invoke(arguments: {"id" => @sequence.id}, context: @ctx)[:steps].last
          assert_equal false, second[:engagement_tracked]
          assert_equal 1, second[:sent]
          refute second.key?(:opened)
          refute second.key?(:clicked)
          assert_includes Stats.description, "engagement_tracked"
        end

        test "steps carry their sent tag and action" do
          @sequence.update!(goal_event_name: "account:connected")
          @step1.update!(sent_tag: "nudged", action_trigger: "goal", action_tag: "Connected", action_exit: true)
          first, second = Stats.new.invoke(arguments: {"id" => @sequence.id}, context: @ctx)[:steps]
          assert_equal "nudged", first[:sent_tag]
          assert_equal({on: "goal", tag: "Connected", exit: true}, first[:action])
          assert_nil second[:action]
        end

        test "another team's sequence is not found" do
          other = create(:sequence)
          assert_raises(ActiveRecord::RecordNotFound) do
            Stats.new.invoke(arguments: {"id" => other.id}, context: @ctx)
          end
        end
      end
    end
  end
end
