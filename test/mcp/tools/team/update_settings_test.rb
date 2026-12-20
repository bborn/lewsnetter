# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Team
      class UpdateSettingsTest < ActiveSupport::TestCase
        setup do
          @tool = UpdateSettings.new # loads Mcp::Tool::Base, which defines Mcp::Tool::ArgumentError
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
        end

        test "sets and clears the marketing send gap on the calling team" do
          other = create(:team)

          result = @tool.invoke(arguments: {"marketing_send_gap_hours" => 48}, context: @ctx)
          assert_equal 48, result[:marketing_send_gap_hours]
          assert_equal 48, @team.reload.marketing_send_gap_hours
          assert_nil other.reload.marketing_send_gap_hours

          @tool.invoke(arguments: {"marketing_send_gap_hours" => nil}, context: @ctx)
          assert_nil @team.reload.marketing_send_gap_hours
        end

        test "refuses a gap past the limit" do
          assert_raises(Mcp::Tool::ArgumentError) do
            @tool.invoke(arguments: {"marketing_send_gap_hours" => 24 * 366}, context: @ctx)
          end
        end

        test "updates the send window and team_get_current reports it" do
          @tool.invoke(arguments: {"send_window_enabled" => true, "send_window_time_zone" => "America/Chicago",
                                   "send_window_days" => [1, 2, 3], "send_window_start_hour" => 9, "send_window_end_hour" => 17}, context: @ctx)
          @team.reload
          assert @team.send_window_enabled
          assert_equal [1, 2, 3], @team.send_window_days
          assert_equal [9, 17, "America/Chicago"], [@team.send_window_start_hour, @team.send_window_end_hour, @team.send_window_time_zone]

          current = GetCurrent.new.invoke(arguments: {}, context: @ctx)
          assert_equal true, current[:send_window_enabled]
          assert_equal [1, 2, 3], current[:send_window_days]
          assert_equal "America/Chicago", current[:send_window_time_zone]
        end

        test "a partial update leaves the gap alone" do
          @team.update!(marketing_send_gap_hours: 24)
          @tool.invoke(arguments: {"send_window_enabled" => true}, context: @ctx)
          assert_equal 24, @team.reload.marketing_send_gap_hours
        end

        test "refuses a bad send window" do
          assert_raises(Mcp::Tool::ArgumentError) do
            @tool.invoke(arguments: {"send_window_time_zone" => "Nope/Nowhere"}, context: @ctx)
          end
          assert_raises(Mcp::Tool::ArgumentError) do
            @tool.invoke(arguments: {"send_window_start_hour" => 20, "send_window_end_hour" => 9}, context: @ctx)
          end
        end

        test "team_get_current reports the gap" do
          @team.update!(marketing_send_gap_hours: 24)
          assert_equal 24, GetCurrent.new.invoke(arguments: {}, context: @ctx)[:marketing_send_gap_hours]
        end
      end
    end
  end
end
