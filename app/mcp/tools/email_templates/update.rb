# frozen_string_literal: true

module Mcp
  module Tools
    module EmailTemplates
      class Update < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::PictureRule

        tool_name "email_templates_update"

        requires_ability :update, ::EmailTemplate
        description <<~DESC
          Updates an existing email template by id. Only provided fields are updated.
          mjml_body is a full MJML document. Put {{body}} directly inside <mj-body>, on its own
          line between your <mj-section> blocks. The campaign's text replaces it and is already
          an <mj-section>, so inside an mj-section, mj-column, mj-text or mj-raw it breaks the
          email or leaves stray tags in it. Also link to {{unsubscribe_url}}; an email without
          one can't be sent. Only put text here that belongs in every email.
          Example: <mjml><mj-body>{{body}}<mj-section><mj-column><mj-text><a
          href="{{unsubscribe_url}}">Unsubscribe</a></mj-text></mj-column></mj-section></mj-body></mjml>
          Other merge tags go in words and links. A picture's address or a style can't get a new one.
          Returns warnings: what is wrong with the saved template. Fix them before you use it.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            name: {type: "string"},
            mjml_body: {type: "string", description: "Full MJML document with {{body}} directly inside <mj-body>"}
          }
        )

        def call(arguments:, context:)
          template = context.team.email_templates.find_by!(id: arguments["id"])
          attrs = arguments.slice("name", "mjml_body")
          check_pictures(attrs, template)
          template.update!(attrs)
          {email_template: serialize_email_template(template), warnings: EmailTemplateCheck.new(template).warnings}
        end
      end
    end
  end
end
