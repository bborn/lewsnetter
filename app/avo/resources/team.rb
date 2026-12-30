class Avo::Resources::Team < Avo::BaseResource
  self.title = :name
  self.includes = []
  # self.search = {
  #   query: -> { query.ransack(id_eq: params[:q], name_cont: params[:q], slug_cont: params[:q], m: "or").result(distinct: false) },
  #   item: -> {
  #     {
  #       title: record.name
  #     }
  #   }
  # }

  def fields
    field :id, as: :id
    field :name, as: :text
    field :slug, as: :text
    field :being_destroyed, as: :boolean, hide_on: :forms
    field :deletion_requested_at, as: :date_time, only_on: :show
    field :deletion_error, as: :text, only_on: :show
    field :time_zone, as: :select, options: -> {
      ActiveSupport::TimeZone.all.map { |tz| ["(GMT#{tz.formatted_offset}) #{tz.name}", tz.name] }.to_h
    }
    field :locale, as: :text
    # Per-team gate for Sequences (UI, enrollment and sending).
    field :sequences_enabled, as: :boolean
    # Sign-up forms are on for every team; this turns them off for one. Limits: blank = the usual.
    field :signup_forms_enabled, as: :boolean
    field :signups_per_form_hour, as: :number
    field :signups_per_day, as: :number
    # The email editor is on for every team; this turns it off for one.
    field :email_builder_enabled, as: :boolean
    # Dollars of AI a month for this team; blank = the app's setting (AI::Allowance).
    field :ai_monthly_limit, as: :number, step: 0.01
    field :ai_use, as: :text, only_on: :show do
      AI::Allowance.new(record).summary
    end
    # Minimum hours between marketing emails to one subscriber; blank = off.
    field :marketing_send_gap_hours, as: :number
    field :send_window_enabled, as: :boolean
    field :send_window_start_hour, as: :number
    field :send_window_end_hour, as: :number
    field :send_window_time_zone, as: :text
    field :users, as: :has_many, through: :memberships
    field :memberships, as: :has_many
    field :invitations, as: :has_many
  end
end
