# frozen_string_literal: true

require "test_helper"
require "support/block_email_tools"

module Mcp
  module Tools
    module Emails
      class BlockGuideTest < ActiveSupport::TestCase
        include BlockEmailTools

        test "explains every type the blocks have, in the team's brand" do
          BrandKit.create!(team: @team, look: {button: {radius: 21}})
          types = Rails.root.join("app/javascript/email_blocks/registry.js").read[/export const BLOCKS = \{.*\z/m].scan(/^  (\w+): \{$/).flatten
          assert_equal types.sort, BlockGuide::TYPES.sort

          result = call(BlockGuide, types: BlockGuide::TYPES)
          assert_equal BlockGuide::TYPES.sort, result[:blocks].keys.sort
          assert_equal 21, result[:blocks]["button"].dig("starts_as", "radius")
          assert_includes result[:house_rules].join, "Never make up"
        end

        test "refuses a type there is not" do
          assert_match(/video/, refusal(BlockGuide, types: ["video"]))
        end
      end
    end
  end
end
