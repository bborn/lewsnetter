# frozen_string_literal: true

module Mcp
  module Tools
    module Subscribers
      class Count < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "subscribers_count"
        read_only
        requires_ability :read, ::Subscriber
        description "Returns the count of subscribers on the calling team, optionally filtered by subscribed status. " \
          "The sample people a new team starts with are never mailed: they are left out of `count` and given as `sample_people`."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          properties: {
            subscribed: {type: "boolean"}
          }
        )

        def call(arguments:, context:)
          scope = context.team.subscribers
          scope = scope.where(subscribed: arguments["subscribed"]) if arguments.key?("subscribed")
          {count: scope.real_people.count, sample_people: scope.samples.count}
        end
      end
    end
  end
end
