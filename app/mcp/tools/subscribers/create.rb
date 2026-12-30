# frozen_string_literal: true

module Mcp
  module Tools
    module Subscribers
      class Create < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "subscribers_create"

        requires_ability :create, ::Subscriber
        description "Creates a subscriber on the calling team, or updates the existing one if external_id matches. Never resubscribes somebody who unsubscribed, bounced or complained: left_unsubscribed is then true. If that person asked to come back, use subscribers_update."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["email"],
          properties: {
            email: {type: "string", format: "email"},
            name: {type: "string"},
            external_id: {type: "string"},
            subscribed: {type: "boolean"},
            custom_attributes: {type: "object"}
          }
        )

        def call(arguments:, context:)
          attrs = arguments.slice("email", "name", "external_id", "subscribed", "custom_attributes")
          attrs["custom_attributes"] = ::Subscribers::AttributeNormalizer.call(attrs["custom_attributes"]) if attrs["custom_attributes"].present?
          existing = if attrs["external_id"].present?
            context.team.subscribers.find_by(external_id: attrs["external_id"])
          end
          if existing
            left = ::Subscribers::Sync.save!(existing, attrs.except("external_id"))
            {subscriber: serialize_subscriber(existing), upserted: true, left_unsubscribed: left}
          else
            sub = context.team.subscribers.new
            left = ::Subscribers::Sync.save!(sub, attrs)
            {subscriber: serialize_subscriber(sub), upserted: false, left_unsubscribed: left}
          end
        end
      end
    end
  end
end
