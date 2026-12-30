# frozen_string_literal: true

module Mcp
  module Tools
    module Subscribers
      class Update < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "subscribers_update"

        requires_ability :update, ::Subscriber
        description "Partially updates a subscriber on the calling team. Only fields provided are changed. Set subscribed to true for somebody who unsubscribed only when that person asked for it."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            email: {type: "string", format: "email"},
            name: {type: "string"},
            subscribed: {type: "boolean"},
            custom_attributes: {type: "object"}
          }
        )

        def call(arguments:, context:)
          sub = context.team.subscribers.find_by!(id: arguments["id"])
          attrs = arguments.slice("email", "name", "subscribed", "custom_attributes")
          attrs["custom_attributes"] = ::Subscribers::AttributeNormalizer.call(attrs["custom_attributes"]) if attrs["custom_attributes"].present?
          sub.update_by_hand(attrs) || raise(ActiveRecord::RecordInvalid.new(sub))
          {subscriber: serialize_subscriber(sub)}
        end
      end
    end
  end
end
