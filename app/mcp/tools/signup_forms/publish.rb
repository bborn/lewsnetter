# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Publish < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_publish"
        requires_ability :manage, ::Team
        requires_approval
        description "Puts a sign-up form on the web, where anybody with the address can use it. Ask the user first. " \
          "Refuses, and says what to fix, while something is missing: Amazon SES that can email anyone, and a " \
          "verified sender address."
        arguments_schema(type: "object", additionalProperties: false, required: ["id"], properties: {id: {type: "integer"}})

        def approval_summary(arguments:, context:)
          "Publish the sign-up form #{record_label(context.team.signup_forms, arguments["id"], :name)}. Anybody with its address can then sign up"
        end

        def call(arguments:, context:)
          form = find_form(arguments, context)
          form.publish! unless form.published?
          {signup_form: describe(form)}
        end
      end
    end
  end
end
