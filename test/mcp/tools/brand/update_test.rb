# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Brand
      class UpdateTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "changes only what was given, and a color brings its dark values" do
          BrandKit.create!(team: @team, name: "Northlight", look: {sizes: {h1: 40}})
          @team.reload

          result = call(Update, colors: {primary: "#7c2d12"}, logo_width: 120)

          kit = BrandKit.find_by!(team: @team)
          assert_equal ["Northlight", 120, 40, "#7c2d12"], [kit.name, kit.logo_width, kit.look.dig("sizes", "h1"), kit.look.dig("colors", "primary")]
          assert kit.look.dig("dark", "primary").present?
          assert_equal kit.look, result[:brand][:changed_from_plain]

          call(Update, colors: {primary: nil}, name: nil)
          kit.reload
          assert_nil kit.name
          assert_nil kit.look.dig("colors", "primary")
          assert_nil kit.look.dig("dark", "primary")
        end

        test "makes the first kit" do
          assert_difference -> { BrandKit.where(team: @team).count }, 1 do
            call(Update, name: "Northlight")
          end
        end

        test "refuses bad values and says why" do
          assert_match(/colors\.primary: must be a hex color/, refusal(Update, colors: {primary: "blue"}))
          assert_match(/https/, refusal(Update, logo_url: "javascript:alert(1)"))
          assert_match(/fonts\.heading: must be one of Georgia/, refusal(Update, fonts: {heading: "Papyrus"}))
          assert_nil BrandKit.find_by(team: @team)
        end

        test "the approval line says it reaches scheduled emails" do
          draft.update_columns(status: "scheduled")
          arguments = {"colors" => {"primary" => "#112233", "accent" => nil}, "logo_url" => "https://example.com/a/long/path/logo.png?v=2", "logo_tone" => nil}
          assert_equal "Change the brand's colors (primary to #112233, accent back to plain), logo url to https://example.com/a/long/path/logo.png?v=2, and logo tone back to plain, also in 1 scheduled email",
            Update.new.approval_summary(arguments: arguments, context: @ctx)
          assert_equal 1, call(Update, name: "New")[:scheduled_emails_changed]
        end

        test "someone who may only read can't change the brand" do
          assert_raises(CanCan::AccessDenied) { Update.new.invoke(arguments: {"name" => "Mine"}, context: Mcp::Tool::Context.new(user: member, team: @team)) }
        end
      end
    end
  end
end
