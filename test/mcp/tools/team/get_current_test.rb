# frozen_string_literal: true

require "test_helper"

module Mcp
  module Tools
    module Team
      class GetCurrentTest < ActiveSupport::TestCase
        setup do
          @user = create(:onboarded_user)
          @team = @user.current_team
          @ctx = Mcp::Tool::Context.new(user: @user, team: @team)
        end

        test "returns id, name, and slug for the context's team" do
          result = GetCurrent.new.invoke(arguments: {}, context: @ctx)
          assert_equal @team.id, result[:id]
          assert_equal @team.name, result[:name]
          assert_equal @team.to_param, result[:slug]
        end

        # The slug is what lewsnetter-rails puts in team_slug, so it must be a
        # value the REST API's Team.find(params[:team_id]) accepts. Teams have
        # no slug column value by default, so team.slug would be nil.
        test "slug is set on a fresh team and resolves back to it" do
          assert_nil @team.slug

          slug = GetCurrent.new.invoke(arguments: {}, context: @ctx)[:slug]
          assert slug.present?
          assert_equal @team, ::Team.find(slug)
        end

        test "metadata is wired" do
          assert_equal "team_get_current", GetCurrent.tool_name
          assert_match(/team/i, GetCurrent.description)
        end
      end
    end
  end
end
