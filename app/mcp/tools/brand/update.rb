# frozen_string_literal: true

module Mcp
  module Tools
    module Brand
      class Update < Mcp::Tool::Base
        include Mcp::Tool::BlockEmails

        WORDS = %w[name logo_url logo_dark_url logo_width logo_tone].freeze

        tool_name "brand_update"
        requires_ability :update, ::BrandKit
        # It changes emails a person already scheduled.
        requires_approval
        description <<~DESC
          Changes how all the team's emails made of blocks look, scheduled ones included. Only do
          this when the person asked for a change to their brand. For one email, use a theme
          operation in emails_edit. Send only what changes; everything else stays. null goes back to the plain look.
        DESC
        arguments_schema(
          type: "object",
          additionalProperties: false,
          minProperties: 1,
          properties: {
            name: {type: ["string", "null"], description: "Shown where there is no logo."},
            logo_url: {type: ["string", "null"], description: "Address of a picture the team uploaded, or one a person already used in an email. A person adds any other logo on the Brand page."},
            logo_dark_url: {type: ["string", "null"], description: "A version for dark backgrounds."},
            logo_width: {type: ["integer", "null"], minimum: ::BrandKit::LOGO_WIDTHS.min, maximum: ::BrandKit::LOGO_WIDTHS.max},
            logo_tone: {type: ["string", "null"], enum: [*::BrandKit::TONES, nil], description: "Whether the logo itself is dark or light."},
            **LOOK
          }
        )

        def approval_summary(arguments:, context:)
          "Change the brand's #{arguments.map { |key, value| changed(key, value) }.to_sentence}#{scheduled_note(context.team)}"
        end

        def call(arguments:, context:)
          # Read again, so a kit saved a moment ago isn't put back.
          kit = ::BrandKit.find_by(team: context.team) || ::BrandKit.new(team_id: context.team.id)
          kit.assign_attributes(arguments.slice(*WORDS))
          refuse_new_logos(kit)
          look = arguments.except(*WORDS)
          within_size("look", look)
          kit.look = by_the_rules { EmailBlocks::Agent.restyle(kit.look, look.deep_stringify_keys) } if look.any?
          # Checked before the save opens a transaction, because the rules run in Node.
          refuse(kit.errors.full_messages) unless kit.valid? && kit.save

          team = ::Team.find(context.team.id)
          {brand: brand(team), scheduled_emails_changed: scheduled(team)}
        rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
          raise Mcp::Tool::ArgumentError, "Nothing was changed. Someone saved the brand at the same moment. Read it with brand_get and try again."
        end

        private

        # The logo loads for everyone who opens an email, so a person picks it.
        def refuse_new_logos(kit)
          return unless kit.valid?
          logos = [kit.logo_url, kit.logo_dark_url].compact - [kit.logo_url_was, kit.logo_dark_url_was]
          new = AcceptedPicture.waiting(::Campaign.new(team: ::Team.find(kit.team_id)), logos)
          refuse(["A person has to add this logo on the Brand page: #{new.first}"]) if new.any?
        end

        # "logo url to https://example.com/logo.png", "colors (primary to #112233)".
        # Every value in full: this is what the person says yes to.
        def changed(key, value)
          name = key.to_s.humanize(capitalize: false)
          return "#{name} back to plain" if value.nil?
          return "#{name} to #{value}" unless value.is_a?(Hash)
          "#{name} (#{value.map { |part, to| changed(part, to) }.join(", ")})"
        end

        def scheduled(team) = team.campaigns.scheduled.where.not(body_blocks: nil).count

        def scheduled_note(team)
          count = scheduled(team)
          ", also in #{count} scheduled #{"email".pluralize(count)}" if count.positive?
        end
      end
    end
  end
end
