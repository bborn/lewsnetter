# frozen_string_literal: true

module Mcp
  module Tools
    module Brand
      class Get < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        tool_name "brand_get"
        read_only
        requires_ability :read, ::BrandKit
        description <<~DESC
          How the team's emails made of blocks look: name, logo, and what differs from the plain
          look in colors, fonts, sizes and buttons. Every block follows it unless told otherwise.
        DESC
        arguments_schema(type: "object", additionalProperties: false, properties: {})

        def call(arguments:, context:)
          {brand: brand(context.team), postal_address: EmailBlocks.brand_for(context.team)[:address]}
        end
      end
    end
  end
end
