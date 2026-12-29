# frozen_string_literal: true

module Mcp
  module Tool
    # What the campaign tools say about whether a campaign can go out. The
    # rules are CampaignSendCheck's, which the Send button uses too; this adds
    # the tool calls that fix what an agent can fix.
    module SendGuard
      SET_SENDER = "To set one here, get its id from sender_addresses_list (or add one with " \
        "sender_addresses_create) and pass it to campaigns_update as sender_address_id."
      SET_TEMPLATE = "To do that here, call email_templates_update with a new mjml_body that has {{body}} directly " \
        "inside <mj-body> and a link to {{unsubscribe_url}}, or give the campaign another template."

      SPREAD_PROPERTY = {
        type: "boolean",
        description: "For a campaign bigger than the AWS account's limit for 24 hours: send as much a day as the " \
          "account may, until everyone has had it. Ask the user first, because it can take days."
      }.freeze
      SPREAD_IT = "To send it over several days, pass spread_over_days: true. Otherwise wait, use a smaller " \
        "segment, or have the team ask Amazon SES for a higher limit."

      private

      # Nil when it fits in what the AWS account may send, or is spread.
      def daily_limit_problem(campaign, arguments)
        return if arguments["spread_over_days"]

        ::Ses::Pace.refresh(campaign.team)
        with_fixes([campaign.daily_limit_problem].compact).first
      end

      # Nil when the campaign can go out.
      def send_problem(campaign, problems = CampaignSendCheck.new(campaign).problems)
        with_fixes(problems).join(" ").presence
      end

      def with_fixes(problems)
        problems.map do |problem|
          case problem
          when CampaignSendCheck::NO_SENDER then "#{problem} #{SET_SENDER}"
          when EmailTemplateCheck::OLD_SAMPLE then "#{problem} #{SET_TEMPLATE}"
          when ->(text) { ::Ses::DailyLimit.problem?(text) } then "#{problem} #{SPREAD_IT}"
          else problem
          end
        end
      end

      def template_warnings(campaign)
        with_fixes(EmailTemplateCheck.campaign_warnings(campaign))
      end
    end
  end
end
