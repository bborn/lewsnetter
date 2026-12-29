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
          "what still keeps it off the web. The address opens once the form is published. embed_code is HTML to paste into the " \
          "team's own site, as a card with its brand kit or plain with the site's own look. Paste it again after a change " \
          "to the questions, the words, the brand kit or the web address. It is null until the form has its web address."
        arguments_schema(type: "object", additionalProperties: false, required: ["id"], properties: {id: {type: "integer"}})

        def call(arguments:, context:)
          form = find_form(arguments, context)
          code = Signups::Embed::STYLES.index_with { Signups::Embed.new(form, it).html } unless form.address_problem
          {signup_form: describe(form).merge(embed_code: code)}
        end
      end
    end
  end
end
