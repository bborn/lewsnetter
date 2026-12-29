# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Brand
      class GetTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "gives the team's own kit, or its name when there is none" do
          BrandKit.create!(team: @stranger, name: "Not yours")
          assert_equal [@team.name, {}], call(Get)[:brand].values_at(:name, :changed_from_plain)

          BrandKit.create!(team: @team, name: "Northlight", logo_url: "https://example.com/logo.png")
          @team.reload
          assert_equal ["Northlight", "https://example.com/logo.png"], call(Get)[:brand].values_at(:name, :logo_url)
        end

        test "not for a team without the editor" do
          @team.update!(email_builder_enabled: false)
          assert_raises(Mcp::Tool::NotAvailable) { call(Get) }
        end
      end
    end
  end
end
