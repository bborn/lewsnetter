# frozen_string_literal: true

module Mcp
  module Tools
    module Emails
      class BlockGuide < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        TYPES = %w[logo heading text image button columns quote coupon divider social footer].freeze
        # What makes these emails good, for agents that only see our tools.
        HOUSE_RULES = [
          "Follow the brand: use color roles such as primary and tint, and leave out every setting that should match the brand.",
          "One idea per email, one main button, room to breathe. Use bg to group a section. Vary the rhythm: a picture, words, a row of columns.",
          "Give a block with its own bg 32 or more above and below, and leave 24 or more under the block before it.",
          "Write like the owner talking to a regular customer: specific, short, concrete. No hype.",
          "Never make up facts, quotes, prices, discounts, deadlines, links or pictures. Leave a gap and tell the person what is missing.",
          "Change only what was asked. Keep the person's facts, names and links exactly."
        ].freeze

        tool_name "emails_block_guide"
        read_only
        requires_ability :read, ::Campaign
        description <<~DESC
          How to design with blocks: the house rules, and each block type's settings, limits and
          advice. Ask once, before you write or restyle blocks, for all the types you will use.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["types"],
          properties: {types: {type: "array", minItems: 1, maxItems: TYPES.size, items: {type: "string", enum: TYPES}}}
        )

        def call(arguments:, context:)
          by_the_rules { {house_rules: HOUSE_RULES, **EmailBlocks::Agent.guide(arguments["types"].uniq, context.team).symbolize_keys} }
        end
      end
    end
  end
end
