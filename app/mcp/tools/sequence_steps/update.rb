# frozen_string_literal: true

module Mcp
  module Tools
    module SequenceSteps
      # Edits the copy and delay of one existing step. Position, template,
      # actions and the sequence's enrollments are not touched.
      class Update < Mcp::Tool::Base
        include Mcp::Tool::PictureRule

        tool_name "sequence_steps_update"
        requires_ability :manage, ::Team
        description "Changes the subject, body (markdown) and/or delay of one sequence step on " \
          "the calling team, by step id from sequence_steps_get. All fields optional but at " \
          "least one is required. delay_minutes is how long the step waits after the previous " \
          "step (or after enrollment for the first step). The step keeps its position and the " \
          "sequence keeps its enrollments. People already waiting on this step stay enrolled and " \
          "keep their scheduled send time, so a new delay applies only to people who reach the " \
          "step after this change. When their email is sent, they get the new subject and body, " \
          "because content is read at send time. Merge tags go in words and links, not in a picture's address. Anyone who already received the step is not sent " \
          "it again. On an active sequence the change is live immediately."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            subject: {type: "string", minLength: 1},
            body: {type: "string", minLength: 1},
            delay_minutes: {type: "integer", minimum: 0}
          }
        )

        def call(arguments:, context:)
          step = ::SequenceStep.joins(:sequence)
            .where(sequences: {team_id: context.team.id}).find_by!(id: arguments["id"])
          changes = {}
          changes[:subject] = arguments["subject"] if arguments.key?("subject")
          changes[:body_markdown] = arguments["body"] if arguments.key?("body")
          changes[:delay_minutes] = arguments["delay_minutes"] if arguments.key?("delay_minutes")
          raise Mcp::Tool::ArgumentError, "Give at least one of subject, body or delay_minutes" if changes.empty?

          check_pictures(changes.stringify_keys, step)
          step.update!(changes)
          {step: Serializers.serialize_sequence_step(step.reload), sequence_id: step.sequence_id}
        rescue ActiveRecord::RecordInvalid => e
          raise Mcp::Tool::ArgumentError, e.record.errors.full_messages.to_sentence
        end
      end
    end
  end
end
