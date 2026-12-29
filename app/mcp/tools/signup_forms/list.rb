# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class List < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_list"
        read_only
        requires_ability :manage, ::Team
        description "Lists the team's sign-up forms, newest first: name, status, web address and tags. " \
          "signup_forms_get has all the settings of one."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          properties: {
            limit: {type: "integer", minimum: 1, maximum: 200, default: 50},
            offset: {type: "integer", minimum: 0, default: 0}
          }
        )

        def call(arguments:, context:)
          forms = context.team.signup_forms
          limit = arguments["limit"] || 50
          offset = arguments["offset"] || 0
          rows = forms.order(id: :desc).limit(limit).offset(offset).map do |form|
            {id: form.id, name: form.name, status: form.status, address: form.url, tags: form.tags}
          end
          {signup_forms: rows, total: forms.count, limit: limit, offset: offset}
        end
      end
    end
  end
end
