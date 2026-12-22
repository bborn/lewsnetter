class Team::SesConfiguration < ApplicationRecord
  # 🚅 add concerns above.

  encrypts :encrypted_access_key_id, :encrypted_secret_access_key
  # 🚅 add attribute accessors above.

  belongs_to :team
  # 🚅 add belongs_to associations above.

  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  STATUSES = %w[unconfigured verifying verified failed].freeze
  HOST = /\A[a-z0-9.-]+\z/i
  # Leaves room for the name of the record in LinkHostProof.
  LONGEST_PENDING_HOST = 240
  # The form ends the sentence.
  ANOTHER_TEAMS_HOST = "is another team's link host. Use another one, or contact support if this one is yours"

  # Together these decide which SES configuration set a send uses.
  CONFIGURATION_SET_ATTRIBUTES = %w[
    encrypted_access_key_id encrypted_secret_access_key region configuration_set_name
  ].freeze

  scope :verified, -> { where(status: "verified") }
  # 🚅 add scopes above.

  validates :region, presence: true
  validates :status, inclusion: {in: STATUSES}
  validates :unsubscribe_host,
    format: {with: HOST, allow_blank: true},
    length: {maximum: 253}
  validate -> { refuse_taken_host(unsubscribe_host, proven: @proven) }, if: :another_unsubscribe_host?
  validate :pending_unsubscribe_host_is_possible, if: -> { pending_unsubscribe_host_changed? && pending_unsubscribe_host.present? }
  # CAN-SPAM physical postal address. Optional in the form (we don't want
  # to block setup) but campaigns inject this into the footer before send.
  # 500 chars is plenty for a multi-line US/intl. address.
  validates :physical_postal_address, length: {maximum: 500}, allow_blank: true
  # 🚅 add validations above.

  normalizes :unsubscribe_host, :pending_unsubscribe_host, with: ->(host) { AllowedHosts.plain(host) }

  # Pasted into a text field. AWS knows no "us-east-1 ".
  normalizes :region, with: ->(region) { region.strip.downcase }

  # Other keys can belong to another AWS account.
  before_save(if: -> { encrypted_access_key_id_changed? || encrypted_secret_access_key_changed? }) do
    self.aws_account_id = nil unless aws_account_id_changed?
  end

  # Links already sent keep opening on it after a change. Another team can have
  # saved the same host since the validation.
  before_save(if: :another_unsubscribe_host?) do
    next if LinkHost.remember(team_id, unsubscribe_host, proven: @proven)

    errors.add(:unsubscribe_host, ANOTHER_TEAMS_HOST)
    throw :abort
  end
  after_save(if: :saved_change_to_unsubscribe_host?) { SignupForm.published.where(team_id: team_id).find_each(&:close_without_address!) }

  # Another account, region or name can mean another configuration set, so the
  # next send has to look it up again (see SesSender.ensure_configuration_set).
  before_save { self.configuration_set_checked_at = nil if (changed & CONFIGURATION_SET_ATTRIBUTES).any? }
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

  # What the form shows: what was typed, the host that waits for its record, or
  # the one in use.
  def link_host = @typed_link_host || pending_unsubscribe_host.presence || unsubscribe_host

  # What a team types. Only a host it had before is used at once. Any other
  # waits in pending_unsubscribe_host until prove_link_host. Everything that
  # makes links reads unsubscribe_host.
  def link_host=(typed)
    @typed_link_host = typed
    host = AllowedHosts.plain(typed)
    if host.empty? || host == AllowedHosts.plain(unsubscribe_host_in_database) || LinkHost.exists?(team_id: team_id, host: host)
      assign_attributes(unsubscribe_host: host, pending_unsubscribe_host: nil)
    else
      self.pending_unsubscribe_host = host
    end
  end

  # Uses a pending host once its record is found. Nil when another host was
  # typed while DNS was asked, false when another team has it by now.
  def prove_link_host(host)
    with_lock do
      next unless pending_unsubscribe_host == host

      @proven = true
      update(unsubscribe_host: host, pending_unsubscribe_host: nil).tap { |saved| restore_attributes unless saved }
    ensure
      @proven = false
    end
  end

  # The host in the links of this team's emails today. Nil when it has none
  # yet: looking doesn't make a name.
  def link_host_now
    return unsubscribe_host if unsubscribe_host.present?
    return UnsubscribeUrlHelper.host_for(team: nil) unless AllowedHosts.customer_domain

    LinkHost.find_by(team_id: team_id, customer_domain: AllowedHosts.customer_domain)&.host
  end

  private

  # An old value can be written in another form. That is no change.
  def another_unsubscribe_host?
    unsubscribe_host.present? && unsubscribe_host != AllowedHosts.plain(unsubscribe_host_in_database)
  end

  # On the app's own host or on another customer's name, a team's links would
  # open as if they were theirs.
  def refuse_taken_host(host, proven:)
    if (problem = AllowedHosts.taken_by_install(host))
      errors.add(:unsubscribe_host, "can't be #{problem}. Use a host on a domain of your own")
    elsif LinkHost.where(host: host).where.not(customer_domain: nil).exists?
      errors.add(:unsubscribe_host, "belongs to another team. Use a host on a domain of your own")
    elsif LinkHost.taken?(team_id, host, proven: proven)
      errors.add(:unsubscribe_host, ANOTHER_TEAMS_HOST)
    end
  end

  # The form has one field for both hosts, so the errors go there.
  def pending_unsubscribe_host_is_possible
    errors.add(:unsubscribe_host, :invalid) unless pending_unsubscribe_host.match?(HOST)
    errors.add(:unsubscribe_host, :too_long, count: LONGEST_PENDING_HOST) if pending_unsubscribe_host.length > LONGEST_PENDING_HOST
    refuse_taken_host(pending_unsubscribe_host, proven: true)
  end
  # 🚅 add methods above.
end
