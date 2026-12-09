# frozen_string_literal: true

module Mcp
  module Tools
    module SequenceSteps
      class Get < Mcp::Tool::Base
        tool_name "sequence_steps_get"
        read_only
        requires_ability :manage, ::Team
        description "Returns the steps of one sequence on the calling team, in send order: id, " \
          "position, subject, body (markdown) and delay. The delay is how long the step waits " \
          "after the previous step (after enrollment for the first step), stored as " \
          "delay_minutes and also given as delay_amount + delay_unit (minutes, hours or days). " \
          "`waiting` is how many active enrollments are currently due to receive that step next."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["sequence_id"],
          properties: {sequence_id: {type: "integer"}}
        )

        def call(arguments:, context:)
          sequence = context.team.sequences.find_by!(id: arguments["sequence_id"])
          waiting = sequence.enrollments.where(state: "active").group(:current_step).count
          steps = sequence.steps.each_with_index.map do |step, index|
            Serializers.serialize_sequence_step(step, waiting: waiting[index] || 0)
          end
          {sequence_id: sequence.id, name: sequence.name, status: sequence.status, steps: steps}
        end
      end
    end
  end
end
