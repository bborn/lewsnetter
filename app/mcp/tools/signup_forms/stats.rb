# frozen_string_literal: true

module Mcp
  module Tools
    module SignupForms
      class Stats < Mcp::Tool::Base
        include Mcp::Tool::SignupFormTool

        tool_name "signup_forms_stats"
        read_only
        requires_ability :manage, ::Team
        description "How the team's sign-up forms did in the last #{::Signups::Numbers::DAYS} days, one or all: views, sign-ups, " \
          "confirmed and the two rates. Views count page loads, so one person can count twice, and known robots don't. " \
          "Sign-ups count each address once per form. Never says who signed up."
        arguments_schema(type: "object", additionalProperties: false, properties: {id: {type: "integer", description: "One form. All of them if left out"}})

        def call(arguments:, context:)
          forms = arguments["id"] ? [find_form(arguments, context)] : context.team.signup_forms.order(id: :desc).to_a
          numbers = ::Signups::Numbers.new(forms)
          {
            days: ::Signups::Numbers::DAYS,
            total: figures(numbers.total),
            signup_forms: forms.map { {id: it.id, name: it.name, status: it.status, **figures(numbers[it])} }
          }
        end

        private

        def figures(row)
          {views: row.views, views_in_the_days_before: row.views_before, signups: row.signups, confirmed: row.confirmed,
           not_confirmed: row.not_confirmed, signups_per_view: row.signup_rate&.round(4), confirmed_per_signup: row.confirmed_rate&.round(4)}
        end
      end
    end
  end
end
