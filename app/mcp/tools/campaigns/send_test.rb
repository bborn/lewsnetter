# frozen_string_literal: true

module Mcp
  module Tools
    module Campaigns
      class SendTest < Mcp::Tool::Base
        include Mcp::Tools::Serializers
        include Mcp::Tool::SendGuard

        tool_name "campaigns_send_test"

        requires_ability :test_send, ::Campaign
        description <<~DESC
          Sends a test copy of the campaign to a team member's email (defaults to the
          calling user's email). Other addresses are refused. Mirrors the test_send controller action: uses the same
          render pipeline, prefixes the subject with [TEST], and never changes campaign
          status or records stats. While the campaign has no sender address, the test comes from the one the team used last. blocking_real_send lists what the email still needs
          (a sender address, an unsubscribe link, a postal address) before it can go to subscribers.
          warnings names a problem with the campaign's template, such as a missing {{body}}.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          required: ["id"],
          properties: {
            id: {type: "integer"},
            recipient_email: {type: "string"}
          }
        )

        def call(arguments:, context:)
          campaign = context.team.campaigns.find_by!(id: arguments["id"])

          recipient = arguments["recipient_email"].presence || context.user.email
          unless context.team.users.where("LOWER(users.email) = ?", recipient.downcase).exists?
            raise Mcp::Tool::ArgumentError, "Test sends can only go to members of this team."
          end
          user_name = [context.user.first_name, context.user.last_name].compact.join(" ").presence || context.user.email

          fake = Subscriber.new(
            team: campaign.team,
            email: recipient,
            name: user_name,
            external_id: "mcp-test-#{context.user.id}",
            subscribed: true,
            custom_attributes: {}
          )

          original_subject = campaign.subject
          campaign.subject = "[TEST] #{original_subject}"

          begin
            result = SesSender.send_bulk(campaign: campaign, subscribers: [fake])
            errors = result.failed.map { |f| f[:error].to_s.sub(/\A(?:render_failed|send_failed):\s*/, "") }
            errors << with_link(result.refusal, context.team) if result.refusal
            errors << "Recipient is on this team's suppression list." if result.suppressed.any?
            sent = errors.empty? && result.message_ids.any?(&:present?)
            errors << "Test send did not return a message ID." if !sent && errors.empty?

            {
              sent: sent,
              recipient_email: fake.email,
              message_ids: result.message_ids,
              errors: errors,
              blocking_real_send: with_fixes(CampaignSendCheck.new(campaign).email_problems),
              warnings: template_warnings(campaign)
            }
          ensure
            campaign.subject = original_subject
          end
        end

        private

        def with_link(refusal, team)
          return refusal unless refusal == CampaignSendCheck::NO_TEST_SENDER

          "#{refusal} That is done at #{app_url(:account_team_sender_addresses, team)}, or with sender_addresses_create."
        end
      end
    end
  end
end
