# frozen_string_literal: true

module Mcp
  module Tools
    module Segments
      class CountMatching < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "segments_count_matching"
        read_only
        requires_ability :read, ::Segment
        description "Returns the number of subscribers matching the segment's predicate, plus the total team subscriber count. Sample people are never mailed: they are left out of both and given as `sample_people`. Returns predicate_error if the predicate is invalid."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"}
          }
        )

        def call(arguments:, context:)
          seg = context.team.segments.find_by!(id: arguments["id"])
          total = context.team.subscribers.real_people.count
          begin
            matching = seg.applies_to(context.team.subscribers)
            {segment_id: seg.id, count: matching.real_people.count, sample_people: matching.samples.count, total_team_subscribers: total, predicate_error: nil}
          rescue Segment::InvalidPredicate => e
            {segment_id: seg.id, count: 0, sample_people: 0, total_team_subscribers: total, predicate_error: e.message}
          end
        end
      end
    end
  end
end
