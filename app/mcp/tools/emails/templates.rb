# frozen_string_literal: true

module Mcp
  module Tools
    module Emails
      class Templates < Mcp::Tool::Base
        available_to(&:email_builder_enabled?)

        tool_name "emails_templates"
        read_only
        requires_ability :read, ::Campaign
        description <<~DESC
          Lists the finished designs a new email made of blocks can start from, with what each is
          for. Give an id to emails_create as template. It arrives in the team's brand, with example
          words and empty links to replace. These are not the MJML templates of email_templates_list.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          properties: {
            purpose: {type: "string", enum: EmailBlocks::Library.purposes},
            for: {type: "string", enum: EmailBlocks::Library.senders, description: "The kind of sender it suits."}
          }
        )

        def call(arguments:, context:)
          found = EmailBlocks::Library.all.select { |t| [nil, t.purpose].include?(arguments["purpose"]) && (arguments["for"].nil? || t.for.include?(arguments["for"])) }
          {templates: found.map { |t| {id: t.id, title: t.title, purpose: t.purpose, for: t.for, example_subject: t.subject} }}
        end
      end
    end
  end
end
