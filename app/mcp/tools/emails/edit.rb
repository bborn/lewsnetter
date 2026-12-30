# frozen_string_literal: true

module Mcp
  module Tools
    module Emails
      class Edit < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        tool_name "emails_edit"
        requires_ability :update, ::Campaign
        description <<~DESC
          Changes a draft email made of blocks. Put everything that belongs together in one call:
          the operations run in order, and all of them happen or none do. If someone changed the
          email since you read it, nothing is saved and you get theirs to work from. Only drafts
          can be changed. Nothing is sent. `words_removed` in the reply lists what is no longer in
          the email: put back what you weren't asked to remove, and tell the person about the rest.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id", "revision", "ops"],
          properties: {
            id: ID,
            label: {type: "string", maxLength: 80, description: "What this does, in the past tense and under eight words, like: Shortened the intro. The person sees it."},
            revision: {type: "string", description: "From emails_read, emails_create or your last edit."},
            ops: {
              type: "array", minItems: 1, maxItems: 60,
              items: {
                type: "object",
                additionalProperties: false,
                required: ["op"],
                properties: {
                  op: {type: "string", enum: %w[insert update remove move theme meta]},
                  id: {type: "string", description: "update, remove, move: the block."},
                  block: {type: "object", description: "insert: {type, props, style, mobile}, and columns for a columns block. Give it an id of your own (letters and digits) if a later operation refers to it. Leave out anything that should follow the brand."},
                  after: {type: "string", description: "insert, move: right after this block. For a run of blocks, chain the ids."},
                  into: {type: "object", description: "insert, move: {id, column, index}, a place in a column of a columns block. column counts from 0."},
                  index: {type: "integer", minimum: 0, description: "insert, move: place in the email, 0 is the top. With no place given, it goes just above the social links and footer, so inserts in order stay in order."},
                  props: {type: "object", description: "update: content settings to change."},
                  style: {type: "object", description: "update: look settings to change. null goes back to the brand."},
                  mobile: {type: "object", description: "update: look settings on phones only, plus hidden."},
                  patch: {type: "object", description: "meta: {subject, preheader}. theme: {colors, fonts, sizes, button, headingWeight}, as in brand_update, for this email only. null goes back to the brand."}
                }
              }
            }
          }
        )

        def call(arguments:, context:)
          within_size("ops", arguments["ops"])
          campaign = find_email(context, arguments["id"])
          return changed_meanwhile(campaign) if arguments["revision"] != EmailBlocks::Autosave.revision(campaign)

          content, touched, removed = by_the_rules { EmailBlocks::Agent.edit(campaign, arguments["ops"].map(&:deep_stringify_keys), plainly: context.turn.present?) }
          result = EmailBlocks::Autosave.new(campaign, whodunnit: nil, drafts_only: true).save(content, revision: arguments["revision"])

          case result.state
          when :saved
            EmailChannel.changed(campaign, label: arguments["label"], turn: context.turn)
            {saved: true, id: campaign.id, revision: EmailBlocks::Autosave.revision(campaign), touched: touched, words_removed: removed, order: order(campaign), **checks(campaign), open_in_editor: editor_url(campaign)}
          when :conflict then changed_meanwhile(campaign)
          else refuse(result.messages)
          end
        end

        private

        def changed_meanwhile(campaign)
          {
            saved: false,
            error: "This email changed after you read it, so nothing was saved. This is the email now. Make your edit again on top of it, and keep what they wrote.",
            email: email(campaign)
          }
        end
      end
    end
  end
end
