module Signups
  # What some forms brought in over the last 30 days. Not longer, because
  # sign-ups that nobody confirms are deleted by then.
  #
  # An address counts once for each form, however often it was typed. One that
  # may not be emailed isn't counted.
  class Numbers
    DAYS = Signup::KEEP_UNCONFIRMED_FOR.in_days.to_i

    Row = Data.define(:views, :views_before, :signups, :confirmed) do
      def not_confirmed = signups - confirmed

      # Nil when there's nothing to divide, or when more signed up than were
      # seen: pasted code can lose its picture.
      def signup_rate = (signups.fdiv(views) if views.positive? && signups <= views)

      def confirmed_rate = (confirmed.fdiv(signups) if signups.positive?)
    end

    def initialize(forms, today: Time.current.utc.to_date)
      from = today - (DAYS - 1)
      days = SignupFormDay.where(signup_form: forms).group(:signup_form_id)
      signups = Signup.where(signup_form: forms, created_at: from.in_time_zone("UTC")..).group(:signup_form_id)
      @ids = forms.map(&:id)
      @views = days.where(day: from..).sum(:views)
      @views_before = days.where(day: (from - DAYS)...from).sum(:views)
      @signups = signups.where.not(state: "blocked").distinct.count(:email)
      @confirmed = signups.where(state: %w[confirmed added]).distinct.count(:email)
    end

    def [](form) = row(form.id)

    def total
      rows = @ids.map { row(it) }
      Row.new(**Row.members.index_with { |name| rows.sum(&name) })
    end

    private

    def row(id) = Row.new(views: @views[id].to_i, views_before: @views_before[id].to_i, signups: @signups[id].to_i, confirmed: @confirmed[id].to_i)
  end
end
