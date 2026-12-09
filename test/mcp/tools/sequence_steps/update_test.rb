# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module SequenceSteps
      class UpdateTest < ActiveSupport::TestCase
        setup do
          @tool = Update.new
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @sequence = create(:sequence, team: @team)
          @first = create(:sequence_step, sequence: @sequence, subject: "Welcome", delay_minutes: 0)
          @step = create(:sequence_step, sequence: @sequence, subject: "Old subject", body_markdown: "Old body", delay_minutes: 1440)
          @sub = create(:subscriber, team: @team)
          @enrollment = @sequence.enrollments.create!(subscriber: @sub, state: "active", enrolled_at: Time.current, current_step: 1,
            next_send_at: 1.day.from_now.change(usec: 0))
        end

        test "changes subject, body and delay" do
          result = @tool.invoke(arguments: {"id" => @step.id, "subject" => "New subject",
                                            "body" => "New body", "delay_minutes" => 4320}, context: @ctx)

          @step.reload
          assert_equal "New subject", @step.subject
          assert_equal "New body", @step.body_markdown
          assert_equal 4320, @step.delay_minutes
          assert_equal "New subject", result[:step][:subject]
          assert_equal 3, result[:step][:delay_amount]
          assert_equal "days", result[:step][:delay_unit]
        end

        test "leaves unspecified fields alone" do
          @tool.invoke(arguments: {"id" => @step.id, "subject" => "Only this"}, context: @ctx)
          @step.reload
          assert_equal "Only this", @step.subject
          assert_equal "Old body", @step.body_markdown
          assert_equal 1440, @step.delay_minutes
        end

        test "keeps the step's position and the enrolled people intact" do
          position = @step.position
          @tool.invoke(arguments: {"id" => @step.id, "subject" => "Changed", "delay_minutes" => 10}, context: @ctx)

          assert_equal position, @step.reload.position
          assert_equal [@first.id, @step.id], @sequence.steps.reload.map(&:id)
          @enrollment.reload
          assert_equal "active", @enrollment.state
          assert_equal 1, @enrollment.current_step
          assert_in_delta 1.day.from_now.to_i, @enrollment.next_send_at.to_i, 5
          assert_equal 1, @sequence.enrollments.count
        end

        test "keeps the backing campaign in step so waiting people get the new copy" do
          @tool.invoke(arguments: {"id" => @step.id, "subject" => "Fresh", "body" => "Fresh body"}, context: @ctx)
          campaign = @step.reload.campaign
          assert_equal "Fresh", campaign.subject
          assert_equal "Fresh body", campaign.body_markdown
          assert_equal "sequence", campaign.status
        end

        test "rejects a blank subject, blank body and negative delay" do
          [{"subject" => ""}, {"body" => " "}, {"delay_minutes" => -1}].each do |change|
            assert_raises(Mcp::Tool::ArgumentError, change.inspect) do
              @tool.invoke(arguments: {"id" => @step.id}.merge(change), context: @ctx)
            end
          end
          @step.reload
          assert_equal "Old subject", @step.subject
          assert_equal "Old body", @step.body_markdown
          assert_equal 1440, @step.delay_minutes
        end

        test "rejects a call that changes nothing" do
          assert_raises(Mcp::Tool::ArgumentError) do
            @tool.invoke(arguments: {"id" => @step.id}, context: @ctx)
          end
        end

        test "cannot reach another team's step" do
          other = create(:sequence_step, subject: "Theirs")
          assert_raises(ActiveRecord::RecordNotFound) do
            @tool.invoke(arguments: {"id" => other.id, "subject" => "Mine now"}, context: @ctx)
          end
          assert_equal "Theirs", other.reload.subject
        end

        test "the description says what happens to people already waiting" do
          assert_match(/already waiting/i, Update.description)
        end
      end
    end
  end
end
