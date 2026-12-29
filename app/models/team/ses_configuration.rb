class Team::SesConfiguration < ApplicationRecord
  # 🚅 add concerns above.

  encrypts :encrypted_access_key_id, :encrypted_secret_access_key
  # 🚅 add attribute accessors above.

  belongs_to :team
  # 🚅 add belongs_to associations above.

  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  STATUSES = %w[unconfigured verifying verified failed].freeze
  FORMER_HOSTS = 20

  scope :verified, -> { where(status: "verified") }
  # Teams whose email links use this host, or did.
  scope :with_link_host, ->(host) {
    where("LOWER(unsubscribe_host) = :host OR EXISTS (SELECT 1 FROM json_each(former_unsubscribe_hosts) WHERE value = :host)", host: host.downcase)
  }
  # 🚅 add scopes above.

  validates :region, presence: true
  validates :status, inclusion: {in: STATUSES}
  validates :unsubscribe_host,
    format: {with: /\A[a-z0-9.-]+\z/i, allow_blank: true},
    length: {maximum: 253}
  # CAN-SPAM physical postal address. Optional in the form (we don't want
  # to block setup) but campaigns inject this into the footer before send.
  # 500 chars is plenty for a multi-line US/intl. address.
  validates :physical_postal_address, length: {maximum: 500}, allow_blank: true
  # 🚅 add validations above.

  # Pasted into a text field. AWS knows no "us-east-1 ".
  normalizes :region, with: ->(region) { region.strip.downcase }

  # Other keys can belong to another AWS account.
  before_save(if: -> { encrypted_access_key_id_changed? || encrypted_secret_access_key_changed? }) do
    self.aws_account_id = nil unless aws_account_id_changed?
  end

  # Emails already written, and those in inboxes, still link to the old host.
  before_save(if: :unsubscribe_host_changed?) do
    hosts = [unsubscribe_host_was, *former_unsubscribe_hosts].compact_blank.map(&:downcase).uniq
    self.former_unsubscribe_hosts = (hosts - [unsubscribe_host.to_s.downcase]).first(FORMER_HOSTS)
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
  # 🚅 add methods above.
end
