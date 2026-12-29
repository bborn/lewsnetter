class Team::SesConfiguration < ApplicationRecord
  # 🚅 add concerns above.

  encrypts :encrypted_access_key_id, :encrypted_secret_access_key
  # 🚅 add attribute accessors above.

  belongs_to :team
  # 🚅 add belongs_to associations above.

  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  STATUSES = %w[unconfigured verifying verified failed].freeze
  # The form ends the sentence.
  ANOTHER_TEAMS_HOST = "is another team's link host. Use another one, or contact support if this one is yours"

  scope :verified, -> { where(status: "verified") }
  # 🚅 add scopes above.

  validates :region, presence: true
  validates :status, inclusion: {in: STATUSES}
  validates :unsubscribe_host,
    format: {with: /\A[a-z0-9.-]+\z/i, allow_blank: true},
    length: {maximum: 253}
  validate :unsubscribe_host_is_free, if: :another_unsubscribe_host?
  # CAN-SPAM physical postal address. Optional in the form (we don't want
  # to block setup) but campaigns inject this into the footer before send.
  # 500 chars is plenty for a multi-line US/intl. address.
  validates :physical_postal_address, length: {maximum: 500}, allow_blank: true
  # 🚅 add validations above.

  normalizes :unsubscribe_host, with: ->(host) { AllowedHosts.plain(host) }

  # Pasted into a text field. AWS knows no "us-east-1 ".
  normalizes :region, with: ->(region) { region.strip.downcase }

  # Other keys can belong to another AWS account.
  before_save(if: -> { encrypted_access_key_id_changed? || encrypted_secret_access_key_changed? }) do
    self.aws_account_id = nil unless aws_account_id_changed?
  end

  # Links already sent keep opening on it after a change. Another team can have
  # saved the same host since the validation.
  before_save(if: :another_unsubscribe_host?) do
    next if LinkHost.remember(team_id, unsubscribe_host)

    errors.add(:unsubscribe_host, ANOTHER_TEAMS_HOST)
    throw :abort
  end
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  STATUSES.each do |s|
    define_method("#{s}?") { status == s }
  end

  def configured?
    encrypted_access_key_id.present? && encrypted_secret_access_key.present?
  end

  # Which Ses::Pace this team sends at. Amazon's limits are per account and
  # region. Until we know the account, teams with the same keys share one.
  def pace_key = "#{aws_account_id.presence || "key-#{keys_digest}"}:#{region}"

  # Both keys, because an access key id alone isn't a secret.
  def keys_digest = Digest::SHA256.hexdigest([encrypted_access_key_id, encrypted_secret_access_key].to_json).first(32)

  def access_key_id_last_four
    encrypted_access_key_id.to_s.last(4)
  end

  # Display-only helper consumed by app/views/account/email_sending/show.html.erb
  # (the BulletTrain shared/attributes/text partial calls `object.public_send(:quota)`
  # to decide whether to render the row).
  def quota
    return nil unless quota_max_send_24h
    "#{quota_sent_last_24h.to_i} / #{quota_max_send_24h}"
  end

  # Returns this team's configured unsubscribe_host if present, otherwise the
  # caller-supplied default. Callers (ApplicationMailer, CampaignRenderer,
  # UnsubscribeUrlHelper) pass in the app-wide default rather than us
  # hard-coding "lewsnetter.dev" in the model.
  def resolved_unsubscribe_host(default:)
    unsubscribe_host.presence || default
  end

  private

  # An old value can be written in another form. That is no change.
  def another_unsubscribe_host?
    unsubscribe_host.present? && unsubscribe_host != AllowedHosts.plain(unsubscribe_host_in_database)
  end

  # On the app's own host or on another customer's name, a team's links would
  # open as if they were theirs.
  def unsubscribe_host_is_free
    if (problem = AllowedHosts.taken_by_install(unsubscribe_host))
      errors.add(:unsubscribe_host, "can't be #{problem}. Use a host on a domain of your own")
    elsif LinkHost.where(host: unsubscribe_host).where.not(customer_domain: nil).exists?
      errors.add(:unsubscribe_host, "belongs to another team. Use a host on a domain of your own")
    elsif LinkHost.taken?(team_id, unsubscribe_host)
      errors.add(:unsubscribe_host, ANOTHER_TEAMS_HOST)
    end
  end
  # 🚅 add methods above.
end
