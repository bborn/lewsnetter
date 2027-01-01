# frozen_string_literal: true

# The custom attributes of a team's subscribers, as `{key => "type1|type2"}`.
# What the team asks in its sign-up forms comes first, answered or not. The MCP
# tool `team_custom_attribute_schema` and the segment cookbook give it to agents.
#
# The names come from everybody, until there are
# CustomAttributeValues::ENOUGH. `limit` is how many people we look at first,
# and how many values of each other attribute, to tell its types.
class Team
  class CustomAttributeSchema
    def initialize(team:, limit: 50)
      @team = team
      @limit = limit
    end

    def call
      return {sample: {}, sample_size: 0} unless @team
      attributes = CustomAttributeValues.new(@team.subscribers, sample: @limit)
      types = attributes.call.transform_values { |values| values.map { |v| infer_type(v) }.uniq.join("|") }
      asked = @team.signup_forms.questions.uniq(&:key).to_h { |question| [question.key, question.answer_type] }
      {sample: asked.merge(types), sample_size: attributes.sampled}
    end

    private

    def infer_type(value)
      case value
      when TrueClass, FalseClass then "boolean"
      when Integer then "integer"
      when Float then "number"
      when Array then "array"
      when Hash then "object"
      when nil then "null"
      else "string"
      end
    end
  end
end
