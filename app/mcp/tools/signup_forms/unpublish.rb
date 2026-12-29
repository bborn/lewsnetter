# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Unpublish < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_unpublish"
        requires_ability :manage, ::Team
        requires_approval
        description "Closes a published sign-up form. Its page then says the form is closed. Somebody who already " \
          "has a confirmation email can still confirm. Ask the user first."
        arguments_schema(type: "object", additionalProperties: false, required: ["id"], properties: {id: {type: "integer"}})

        def approval_summary(arguments:, context:)
          "Close the sign-up form #{record_label(context.team.signup_forms, arguments["id"], :name)}. Nobody can sign up with it until it's published again"
        end

        def call(arguments:, context:)
          form = find_form(arguments, context)
          raise Mcp::Tool::ArgumentError, "This form isn't published (its status is #{form.status})." unless form.published?
          form.close!
          {signup_form: describe(form)}
        end
      end
    end
  end
end
