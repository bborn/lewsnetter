# frozen_string_literal: true

require "test_helper"

module Mcp
  module Skill
    class SegmentCookbookTest < ActiveSupport::TestCase
      setup do
        @user = create(:onboarded_user)
        @team = @user.current_team
      end

      def cookbook
        skill = Loader.load_all.find { it.name == "segment-cookbook" }
        Renderer.new(skill: skill, context: Mcp::Tool::Context.new(user: @user, team: @team)).call
      end

      def example = cookbook[/Example with one of those keys:\s+```sql\n(.+?)\n```/m, 1]

      # What the example finds, with the made-up value replaced.
      def found_by(sql)
        assert_empty Segment.validate_predicate(sql)
        @team.subscribers.where(sql).pluck(:email)
      end

      test "the example works for a name with a space, a dot or a quote" do
        ["favorite meal", "address.city", "plan", "chef's pick", "the \"big\" one"].each do |name|
          @team.subscribers.delete_all
          @team.subscribers.create!(email: "a@example.com", subscribed: true, custom_attributes: {name => "some_value"})
          @team.subscribers.create!(email: "b@example.com", subscribed: true, custom_attributes: {name => "another"})

          assert_equal ["a@example.com"], found_by(example), name
        end
      end

      test "the example compares text, not a list" do
        @team.subscribers.create!(email: "a@example.com", subscribed: true, custom_attributes: {"topics" => ["Baking"], "city" => "some_value"})

        assert_includes example, "city"
      end

      test "it lists 50 names, questions of sign-up forms first, and says how many more there are" do
        @team.subscribers.create!(email: "a@example.com", custom_attributes: (1..60).to_h { ["detail_#{it}", "x"] })
        @team.signup_forms.create!(name: "Blog", headline: "News", extra_fields: [{"key" => "favorite_meal", "label" => "Favorite meal?"}])

        text = cookbook
        names = text.scan(/^- `(\w+)` \(string\)$/).flatten
        assert_equal 50, names.size
        assert_equal "favorite_meal", names.first
        assert_includes text, "11 more"
      end

      test "a team without attributes is told how to add some" do
        assert_includes cookbook, "don't have any `custom_attributes` populated yet"
      end
    end
  end
end
