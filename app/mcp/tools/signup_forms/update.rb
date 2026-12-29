# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Update < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        # What people agree to, where they are sent, and an email in the team's name.
        ASK_FIRST = {
          "public_name" => "name people see",
          "consent_line" => "consent line",
          "redirect_url" => "page people are sent to",
          "confirmation_subject" => "confirmation email's subject",
          "confirmation_message" => "confirmation email's message",
          "confirmation_button" => "confirmation email's button",
          "sender_address_id" => "sender",
          "sequence_id" => "sequence it starts"
        }.freeze

        tool_name "signup_forms_update"
        requires_ability :manage, ::Team
        requires_approval { |arguments| arguments.keys.intersect?(ASK_FIRST.keys) }
        description "Changes a sign-up form. On a published form the change is live at once. Its web address stays " \
          "the same. Ask the user before changing the consent line, the redirect, the sender, the sequence or the wording of " \
          "the confirmation email. Whether people have to confirm can only be changed by a person, in the web app."
        arguments_schema(
          type: "object", additionalProperties: false, required: ["id"],
          properties: {id: {type: "integer"}, **Mcp::Tool::SignupFormTool::SETTINGS}
        )

        def approval_summary(arguments:, context:)
          changes = ASK_FIRST.slice(*arguments.keys).map do |setting, label|
            "#{label}: #{shown(setting, arguments[setting], context)}"
          end
          "Change the sign-up form #{record_label(context.team.signup_forms, arguments["id"], :name)}. #{changes.join("; ")}"
        end

        def call(arguments:, context:)
          form = find_form(arguments, context)
          form.update!(arguments.slice(*Mcp::Tool::SignupFormTool::SETTINGS.keys.map(&:to_s)))
          {signup_form: describe(form)}
        end

        private

        def shown(setting, value, context)
          case setting
          when "sender_address_id" then record_label(context.team.sender_addresses, value, :email)
          when "sequence_id" then value ? record_label(context.team.sequences, value, :name) : "none"
          else "\"#{value}\""
          end
        end
      end
    end
  end
end
