class Team < ApplicationRecord
  include Teams::Base
  include Webhooks::Outgoing::TeamSupport
  include Teams::Deletion
  include Teams::Subscribed

  # 🚅 add concerns above.

  # On for every team, unless it is turned off for one. The column itself still
  # says false: another default would make SQLite rebuild the whole table.
  attribute :email_builder_enabled, default: true

  # 🚅 add belongs_to associations above.

  # Before subscribers/segments so enrollments go first on team destroy.
  has_many :sequences, dependent: :destroy
  has_many :signup_forms, dependent: :destroy
  has_many :signups
  has_many :subscribers, dependent: :destroy
  has_many :companies, dependent: :destroy
  has_many :events, dependent: :destroy
  # Before segments: a segment can't be destroyed while a campaign uses it.
  has_many :campaigns, dependent: :destroy
  has_many :segments, dependent: :destroy
  has_many :email_templates, dependent: :destroy
  has_many :sender_addresses, dependent: :destroy
  has_many :subscriber_imports, class_name: "Subscribers::Import", dependent: :destroy
  has_many :chats, dependent: :destroy
  # Per-team blocklist of addresses we will never send to. Auto-populated
  # from hard bounces + complaints; manually managed via the Suppressions
  # settings page. See app/models/suppression.rb.
  has_many :suppressions, class_name: "Suppression", dependent: :destroy
  # Permanent email images embedded in sent emails. DELIBERATELY no
  # `dependent: :destroy`: an EmailImage must outlive the team, because
  # emails already delivered to recipients' inboxes reference its URL
  # forever. Destroying a team must NOT purge its email images. See
  # app/models/email_image.rb for the full rationale.
  has_many :email_images
  has_many :brand_readings, dependent: :delete_all
  # Kept when the team goes (AI::Allowance).
  has_many :ai_credits, class_name: "AI::Credit", dependent: :nullify
  has_many :ai_purchases, class_name: "AI::Purchase", dependent: :nullify
  has_many :ai_spends, class_name: "AI::Spend", dependent: :nullify
  # 🚅 add has_many associations above.

  # 🚅 add oauth providers above.

  has_one :ses_configuration, class_name: "Team::SesConfiguration", dependent: :destroy
  # Phase 1 of domain-verification is single-domain per team. The underlying
  # table allows many; the has_one keeps the wizard simple and reflects
  # today's product surface.
  has_one :ses_domain, class_name: "Team::SesDomain", dependent: :destroy
  # How its block emails look. Nil until someone saves one.
  has_one :brand_kit, dependent: :destroy
  # Its own key for the AI, if it saved one.
  has_one :ai_key, class_name: "AI::Key", dependent: :destroy
  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  # Minimum hours between two marketing emails to one subscriber (see
  # MarketingSendGap). Nil means no gap. Capped at a year.
  validates :marketing_send_gap_hours, numericality: {only_integer: true, greater_than: 0, less_than_or_equal_to: 24 * 365}, allow_nil: true
  validates :send_window_start_hour, numericality: {only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 23}
  validates :send_window_end_hour, numericality: {only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 24}
  validates :signups_per_form_hour, :signups_per_day, numericality: {only_integer: true, greater_than: 0}, allow_nil: true
  validates :ai_monthly_limit, numericality: {greater_than_or_equal_to: 0}, allow_nil: true
  validate :send_window_is_coherent
  # 🚅 add validations above.

  # Blank or 0 from a form or API call means "no gap".
  before_validation do
    self.marketing_send_gap_hours = nil if marketing_send_gap_hours_before_type_cast.to_s.strip.in?(["", "0"])
  end
  # Form-encoded API calls send weekdays as strings ("1"); store integers, sorted.
  before_validation do
    if send_window_days.is_a?(Array)
      self.send_window_days = send_window_days
        .map { |d| (d.is_a?(String) && d.strip.match?(/\A\d+\z/)) ? d.to_i : d }
        .then { |days| days.all?(Integer) ? days.uniq.sort : days }
    end
  end
  # Seed every brand-new team with sample subscribers + a draft campaign
  # so the first thing a user sees isn't an empty dashboard. Idempotent;
  # globally skippable via LEWSNETTER_SKIP_SEEDING for the test suite +
  # programmatic team-creation paths (e.g. seed scripts, factories).
  after_create_commit :seed_sample_data
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # Whether the team works with emails made of blocks. The switch
  # (`email_builder_enabled`) is about new ones: turned off, the emails the team
  # already has can still be changed, with the brand and tools that go with them.
  def block_emails?
    email_builder_enabled? || campaigns.where.not(body_blocks: nil).exists?
  end

  def seed_sample_data
    Teams::SampleDataSeeder.call(self)
  end

  # The only paywalled actions are connecting SES (saving AWS credentials) and
  # sending (Teams::Subscribed#sending_paid_for?). Everything else in the app is free. A team passes the gate if it has
  # an active billing subscription, or if any member with a verified email
  # matches the comma-separated BILLING_EXEMPT_EMAILS allowlist (operator
  # accounts).
  #
  # Each entry is either:
  #   - an exact email           e.g. "jane@example.com" (compared whole)
  #   - or a domain wildcard     e.g. "@example.com" (matches any address
  #                                    ending in that domain — used in tests)
  def billing_exempt?
    entries = ENV.fetch("BILLING_EXEMPT_EMAILS", "").split(",").map { |e| e.strip.downcase }.reject(&:blank?)
    exact, domains = entries.partition { |e| !e.start_with?("@") }
    domains = domains.reject { |d| d == "@" }
    return false if exact.empty? && domains.empty?

    clauses = []
    binds = []
    if exact.any?
      clauses << "LOWER(users.email) IN (?)"
      binds << exact
    end
    domains.each do |domain|
      clauses << "LOWER(users.email) LIKE ? ESCAPE '\\'"
      binds << "%#{self.class.sanitize_sql_like(domain)}"
    end
    users.where.not(email_verified_at: nil).where(clauses.join(" OR "), *binds).exists?
  end

  def send_window_is_coherent
    days = send_window_days
    if !days.is_a?(Array) || !days.all? { |d| d.is_a?(Integer) && d.between?(0, 6) }
      errors.add(:send_window_days, "must be weekday numbers 0 (Sunday) to 6 (Saturday)")
    elsif send_window_enabled? && days.empty?
      errors.add(:send_window_days, "can't be empty while the send window is on")
    end
    if send_window_start_hour && send_window_end_hour && send_window_start_hour >= send_window_end_hour
      errors.add(:send_window_end_hour, "must be after the start hour")
    end
    if send_window_time_zone.present? && SendWindow.find_zone(send_window_time_zone).nil?
      errors.add(:send_window_time_zone, "isn't a valid time zone")
    end
  end

  # The team's name under CUSTOMER_DOMAIN, made at first use. Nil without the
  # setting. Kept, because every link in an email asks for it.
  def customer_host
    return unless persisted? && (domain = AllowedHosts.customer_domain)

    @customer_host ||= LinkHost.customer_host(self, domain)
  end

  # Who a test is from while its campaign has nobody chosen: the confirmed
  # address that the last campaign went out from.
  def usual_sender
    sender_addresses.where(verified: true).left_joins(:campaigns).group("sender_addresses.id")
      .order(Arel.sql("MAX(campaigns.sent_at) DESC, MAX(campaigns.id) DESC, sender_addresses.id")).first
  end

  # 🚅 add methods above.
end
