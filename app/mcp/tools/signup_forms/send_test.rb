# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class SendTest < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_send_test"
        requires_ability :manage, ::Team
        description "Sends a form's confirmation email to the calling user's own address, and to nobody else. " \
          "The subject starts with [TEST], and the button in it leads nowhere."
        arguments_schema(type: "object", additionalProperties: false, required: ["id"], properties: {id: {type: "integer"}})

        def call(arguments:, context:)
          form = find_form(arguments, context)
          result = Signups::ConfirmationSender.new(form).call(
            to: context.user.email, url: "https://#{form.host}/confirm/test", subject: "[TEST] #{form.confirmation_subject}"
          )
          {sent: result.outcome == :sent, recipient_email: context.user.email, error: result.error}
        end
      end
    end
  end
end
