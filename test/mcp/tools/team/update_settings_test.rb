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

        test "team_get_current reports the gap" do
          @team.update!(marketing_send_gap_hours: 24)
          assert_equal 24, GetCurrent.new.invoke(arguments: {}, context: @ctx)[:marketing_send_gap_hours]
        end
      end
    end
  end
end
