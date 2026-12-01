# frozen_string_literal: true

module Mcp
  module Tools
    module EmailTemplates
      class Delete < Mcp::Tool::Base
        include Mcp::Tools::Serializers

        tool_name "email_templates_delete"

        requires_ability :destroy, ::EmailTemplate
        requires_approval
        description "Deletes an email template by id from the calling team. Refused while a scheduled or sending campaign or an active or paused sequence uses it. Other campaigns that reference it have their email_template_id set to null, and steps of draft sequences become plain text."
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"}
          }
        )

        def approval_summary(arguments:, context:)
          "Delete email template #{record_label(context.team.email_templates, arguments["id"], :name)}"
        end

        def call(arguments:, context:)
          template = context.team.email_templates.find_by!(id: arguments["id"])
          id = template.id
          if template.destroy
            {deleted: true, id: id}
          else
            {error: template.errors.full_messages.join(", ")}
          end
        end
      end
    end
  end
end
