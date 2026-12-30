# frozen_string_literal: true

module Mcp
  module Tools
    module Emails
      class Create < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        # Turned off, the switch leaves only the emails a team has.
        available_to(&:email_builder_enabled?)

        tool_name "emails_create"
        requires_ability :create, ::Campaign
        description <<~DESC
          Starts a designed email made of blocks, as a draft campaign in the team's brand. A
          person can open it in the visual editor. Use this for a newsletter or announcement
          that should look good, and campaigns_create for a plain Markdown one. Call
          emails_block_guide first to write the blocks well. Give blocks, or copy_from to start
          from an earlier email, or template to start from one of ours (emails_templates lists
          them), then replace its example words with emails_edit. With none of these it starts
          from a short example. A footer with the
          postal address and unsubscribe link is added when there is none. Nothing is sent.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["subject"],
          properties: {
            subject: {type: "string", minLength: 1},
            preheader: {type: "string", description: "The line inboxes show after the subject."},
            blocks: {
              type: "array", minItems: 1, maxItems: 300, items: {type: "object"},
              description: "Top to bottom, each {type, props, style, mobile}, and columns for a columns block. Leave out anything that should follow the brand."
            },
            copy_from: {type: "integer", description: "The id of an email made of blocks to copy. Its sender comes along, its audience doesn't."},
            template: {type: "string", description: "The id of a template, from emails_templates."},
            sender_address_id: {type: "integer", description: "From sender_addresses_list."},
            segment_id: {type: "integer", description: "Who gets it, from segments_list."}
          }
        )

        def call(arguments:, context:)
          within_size("blocks", arguments["blocks"])
          raise Mcp::Tool::ArgumentError, "Give only one of blocks, copy_from and template, not both." if arguments.values_at("blocks", "copy_from", "template").compact.many?

          original = find_email(context, arguments["copy_from"]) if arguments["copy_from"]
          template = from_template(arguments["template"], context.team) if arguments["template"]
          doc = original&.body_blocks || template&.fetch(:body_blocks) || (arguments["blocks"] ? by_the_rules { EmailBlocks::Agent.start(arguments["blocks"].map(&:deep_stringify_keys)) } : EmailBlocks.starter)
          campaign = context.team.campaigns.new(
            subject: arguments["subject"],
            preheader: arguments["preheader"] || original&.preheader || template&.fetch(:preheader),
            body_blocks: doc,
            sender_address_id: arguments["sender_address_id"] || original&.sender_address_id,
            segment_id: arguments["segment_id"]
          )
          # Checked before the save opens a transaction, because the rules run in Node.
          refuse(campaign.errors.full_messages) unless campaign.valid? && campaign.save

          {email: email(campaign), **checks(campaign), open_in_editor: editor_url(campaign)}
        end

        private

        def from_template(id, team)
          found = EmailBlocks::Library.find(id) or raise Mcp::Tool::ArgumentError, "There is no template “#{id}”. Call emails_templates for the list."
          EmailBlocks::Library.start(found, team)
        end
      end
    end
  end
end
