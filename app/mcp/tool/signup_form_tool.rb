# frozen_string_literal: true

module Mcp
  module Tool
    # What the signup_forms_* tools share. They never return who signed up or
    # what anybody typed: strangers write that, and an agent would read it.
    module SignupFormTool
      extend ActiveSupport::Concern

      # Whether people are asked to confirm isn't here on purpose. Only a person
      # can turn that off, in the web app.
      SETTINGS = {
        name: {type: "string", description: "For the team only, except that the page's address is made from it"},
        headline: {type: "string"},
        intro: {type: "string"},
        ask_first_name: {type: "boolean", description: "Ask for a first name. Visitors can leave it empty."},
        extra_fields: {
          type: "array", maxItems: ::SignupForm::MAX_EXTRA_FIELDS,
          description: "More questions with a short text answer. Each answer is saved as the custom attribute `key`.",
          items: {type: "object", additionalProperties: false, required: %w[key label], properties: {key: {type: "string"}, label: {type: "string"}}}
        },
        button_label: {type: "string"},
        consent_line: {type: "string", description: "Under the button: what people agree to. Saved with each sign-up."},
        tags: {
          type: "array", maxItems: ::SignupForm::MAX_TAGS, items: {type: "string"},
          description: "Put on everybody who confirms. To send to them later, make a segment from the tag."
        },
        sender_address_id: {type: "integer", description: "Who the confirmation email is from (see sender_addresses_list)"},
        confirmation_subject: {type: "string"},
        confirmation_message: {type: "string", description: "The one paragraph in the confirmation email"},
        confirmation_button: {type: "string", description: "The button in the confirmation email, like \"Yes, add me\""},
        thanks_heading: {type: "string", description: "Shown after they confirm"},
        thanks_message: {type: "string"},
        redirect_url: {type: "string", description: "An https:// page to send people to after they confirm. Empty for none."}
      }.freeze

      included { team_switch :signup_forms_enabled, "Sign-up forms aren't turned on for this team." }

      private

      def find_form(arguments, context) = context.team.signup_forms.find_by!(id: arguments["id"])

      def describe(form)
        {
          id: form.id,
          status: form.status,
          closed_reason: form.closed_reason,
          address: form.url,
          **SETTINGS.keys.index_with { form.public_send(it) },
          confirmation_required: form.confirmation_required,
          to_fix_before_publishing: form.publish_problems,
          published_at: form.published_at&.iso8601,
          created_at: form.created_at.iso8601,
          updated_at: form.updated_at.iso8601
        }
      end
    end
  end
end
