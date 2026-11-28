# frozen_string_literal: true

module Mcp
  module Tools
    module SenderAddresses
      class Get < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "sender_addresses_get"
        read_only
        requires_ability :read, ::SenderAddress
        description "Fetches a single sender address by id, including its optional reply_to. Raises RecordNotFound if it does not belong to the calling team."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"}
          }
        )

        def call(arguments:, context:)
          sa = context.team.sender_addresses.find_by!(id: arguments["id"])
          {sender_address: serialize_sender_address(sa)}
        end
      end
    end
  end
end
