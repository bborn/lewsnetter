# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module SequenceSteps
      class GetTest < ActiveSupport::TestCase
        setup do
          @tool = Get.new
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
          @sequence = create(:sequence, team: @team)
          @first = create(:sequence_step, sequence: @sequence, subject: "Welcome", body_markdown: "Hello there", delay_minutes: 0)
          @second = create(:sequence_step, sequence: @sequence, subject: "Checking in", body_markdown: "How is it going?", delay_minutes: 2880)
        end

        test "returns the steps in order with subject, body and delay" do
          result = @tool.invoke(arguments: {"sequence_id" => @sequence.id}, context: @ctx)

          assert_equal @sequence.id, result[:sequence_id]
          assert_equal [@first.id, @second.id], result[:steps].map { |s| s[:id] }
          assert_equal [1, 2], result[:steps].map { |s| s[:position] }
          step = result[:steps].last
          assert_equal "Checking in", step[:subject]
          assert_equal "How is it going?", step[:body]
          assert_equal 2880, step[:delay_minutes]
          assert_equal 2, step[:delay_amount]
          assert_equal "days", step[:delay_unit]
        end

        test "counts the people waiting on each step" do
          create(:subscriber, team: @team).then do |sub|
            @sequence.enrollments.create!(subscriber: sub, state: "active", enrolled_at: Time.current, current_step: 1, next_send_at: 1.day.from_now)
          end
          result = @tool.invoke(arguments: {"sequence_id" => @sequence.id}, context: @ctx)

          assert_equal [0, 1], result[:steps].map { |s| s[:waiting] }
        end

        test "cannot reach another team's sequence" do
          other = create(:sequence, name: "Other team")
          assert_raises(ActiveRecord::RecordNotFound) do
            @tool.invoke(arguments: {"sequence_id" => other.id}, context: @ctx)
          end
        end

        test "is read only" do
          assert Get.read_only?
        end
      end
    end
  end
end
