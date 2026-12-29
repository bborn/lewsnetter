# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Create < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_create"
        requires_ability :manage, ::Team
        description "Makes a sign-up form as a draft, which nobody else can open. Needs a name and a headline; " \
          "everything else has plain wording to start with. People get an email asking them to confirm, and are " \
          "added to the list when they do. Try it with signup_forms_send_test, then use signup_forms_publish."
        arguments_schema(
          type: "object", additionalProperties: false, required: %w[name headline],
          properties: Mcp::Tool::SignupFormTool::SETTINGS
        )

        def call(arguments:, context:)
          form = context.team.signup_forms.create!(arguments.slice(*Mcp::Tool::SignupFormTool::SETTINGS.keys.map(&:to_s)))
          {signup_form: describe(form)}
        end
      end
    end
  end
end
