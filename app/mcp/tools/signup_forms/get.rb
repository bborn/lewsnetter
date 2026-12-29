# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Get < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_get"
        read_only
        requires_ability :manage, ::Team
        description "One sign-up form: its settings, status and web address, and in to_fix_before_publishing " \
          "what still keeps it off the web. The address opens once the form is published."
        arguments_schema(type: "object", additionalProperties: false, required: ["id"], properties: {id: {type: "integer"}})

        def call(arguments:, context:)
          {signup_form: describe(find_form(arguments, context))}
        end
      end
    end
  end
end
