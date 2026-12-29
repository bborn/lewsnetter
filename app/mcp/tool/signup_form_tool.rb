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
        public_name: {type: "string", description: "Optional. What people sign up for, like \"the Sunday notes\". Used in \"Add sam@example.com to the Sunday notes?\" and in the confirmation email."},
        headline: {type: "string"},
        intro: {type: "string"},
        ask_first_name: {type: "boolean", description: "Ask for a first name. Visitors can leave it empty unless first_name_required."},
        first_name_required: {type: "boolean", description: "Only matters with ask_first_name"},
        extra_fields: {
          type: "array", maxItems: ::SignupForm::MAX_QUESTIONS,
          description: "More questions, in this order. Each answer is saved as the custom attribute `key`: choose_several as a list, " \
            "checkbox as true or false, the others as text. Sending this replaces all the questions, so start from what signup_forms_get says. " \
            "Visitors choose the answers, so never use a key that decides who gets what, like plan or vip.",
          items: {
            type: "object", additionalProperties: false, required: %w[key label],
            properties: {
              key: {type: "string", description: "Small letters, digits and _. Keep it when you change a question"},
              label: {type: "string"},
              kind: {type: "string", enum: ::SignupForm::Question::KINDS.keys, default: "short_text"},
              required: {type: "boolean", default: false},
              choices: {type: "array", maxItems: ::SignupForm::Question::MAX_CHOICES, items: {type: "string"}, description: "For choose_one and choose_several: 2 or more"}
            }
          }
        },
        button_label: {type: "string"},
        consent_line: {type: "string", description: "Under the button: what people agree to. Saved with each sign-up."},
        tags: {
          type: "array", maxItems: ::SignupForm::MAX_TAGS, items: {type: "string"},
          description: "Put on everybody who confirms. To send to them later, make a segment from the tag."
        },
        sender_address_id: {type: "integer", description: "Who the confirmation email is from (see sender_addresses_list)"},
        sequence_id: {
          type: ["integer", "null"],
          description: "A sequence to start when somebody confirms, null for none. Only one with trigger_type \"form\" " \
            "(see sequences_list), which a person sets in the web app"
        },
        confirmation_subject: {type: "string"},
        confirmation_message: {type: "string", description: "The one paragraph in the confirmation email"},
        confirmation_button: {type: "string", description: "The button in the confirmation email, like \"Yes, add me\""},
        thanks_heading: {type: "string", description: "Shown after they confirm"},
        thanks_message: {type: "string"},
        redirect_url: {type: "string", description: "An https:// page to send people to after they confirm. Empty for none."}
      }.freeze

      included { available_to(&:signup_forms_enabled?) }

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
