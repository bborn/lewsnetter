class Subscriber < ApplicationRecord
  include Mailkick::Model

  has_subscriptions
  # 🚅 add concerns above.

  # PII at rest — only `email` is encrypted (deterministic so find_by + the
  # lewsnetter-rails upsert path still work). `name` is plaintext: it's
  # low-stakes PII (LinkedIn, bylines, business cards) and non-deterministic
  # encryption made search/LIKE impossible, breaking subscriber search,
  # cmd-K, and any segment filtering on name. The DecryptSubscriberNames
  # migration (2026-05-18) backfilled all existing rows to plaintext.
  #
  # `custom_attributes` is also intentionally plaintext: the segment compiler
  # runs json_extract() at the SQL layer, which would return ciphertext junk
  # if the column were encrypted. The tradeoff is documented in /privacy:
  # email is encrypted; everything else is filesystem-encrypted only
  # (Hetzner volume + Cloudflare R2 server-side encryption).
  #
  # support_unencrypted_data on email keeps reads working for any legacy
  # plaintext rows from before the email encryption rollout.
  encrypts :email, deterministic: true, support_unencrypted_data: true

  # Emails are stored stripped and lowercase, so the same address can't end up
  # on two rows because of how it was typed. Declared after `encrypts` so the
  # value is normalized before it is encrypted. Rows saved before this only
  # carry their typed capitals until they are next saved; see `with_email`.
  normalizes :email, with: ->(email) { email.strip.downcase }

  # 🚅 add attribute accessors above.

  belongs_to :team
  belongs_to :company, optional: true
  # 🚅 add belongs_to associations above.

  has_many :events, dependent: :destroy
  # Per-campaign delivery rows for this subscriber. Lets us answer "what
  # have we sent this person, and how did it land?" — and they cascade so
  # GDPR-style subscriber deletes don't leave orphan delivery rows.
  has_many :deliveries, dependent: :destroy
  has_many :sequence_enrollments, dependent: :delete_all
  # The record of what they agreed to on a sign-up form.
  has_many :signups, dependent: :delete_all
  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  scope :subscribed, -> { where(subscribed: true) }
  scope :unsubscribed, -> { where(subscribed: false) }
  # Taken off the list here. Somebody a source app sent as `subscribed: false`
  # has none of these dates.
  scope :who_left, -> { unsubscribed.where("COALESCE(subscribers.unsubscribed_at, subscribers.bounced_at, subscribers.complained_at) IS NOT NULL") }

  # Subscribers whose email is any of `emails`, whatever the capitals.
  #
  # Use this instead of `where(email:)`/`find_by(email:)`. `normalizes` lowercases
  # query values as well, so those only find rows stored in lowercase, and
  # rows saved before emails were lowercased still hold their typed capitals
  # (the column is deterministically encrypted, so a lookup is an exact match on
  # ciphertext). Here each address is looked up in its lowercase form, as typed,
  # and in the capitalizations people usually type (see `email_spellings`).
  scope :with_email, ->(*emails) {
    spellings = emails.flatten.flat_map { |email| email_spellings(email) }.uniq
    next none if spellings.empty?

    where(stored_email_in(spellings))
  }

  # The people Teams::SampleDataSeeder gives a new team, and everyone else.
  # Campaigns and sequences only go to `real_people`. A sample whose address or
  # external ID was changed is somebody's own by then, so it counts as real.
  scope :samples, -> { where(external_id: SAMPLE_IDS).where(sample_email) }
  scope :real_people, -> {
    where(external_id: nil).or(where.not(external_id: SAMPLE_IDS)).or(where(sample_email.not))
  }
  SAMPLE_IDS = Teams::SampleDataSeeder::SAMPLE_SUBSCRIBERS.pluck(:external_id).freeze
  SAMPLE_EMAILS = Teams::SampleDataSeeder::SAMPLE_SUBSCRIBERS.pluck(:email).freeze
  # 🚅 add scopes above.

  validates :email, presence: true
  validates :external_id, uniqueness: {scope: :team_id, allow_nil: true}
  # 🚅 add validations above.

  # Blank from a form or API call means "no external ID". Not `normalizes`,
  # which also rewrites query values: a lookup by "" would become IS NULL and
  # match any subscriber without an external ID.
  before_validation { self.external_id = external_id.presence }
  before_save :set_email_domain
  before_create :keep_address_unsubscribed
  after_destroy { Signup.where(team_id: team_id, email: email, subscriber_id: nil).delete_all }
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # Tags live in their own column, not custom_attributes: the source-app
  # sync replaces custom_attributes wholesale and would wipe them. Segments
  # filter on them as "subscribers.tags".
  def add_tag!(name)
    name = name.to_s.strip
    return if name.empty?
    with_lock do
      update!(tags: tags | [name]) unless tags.include?(name)
    end
  end

  # Somebody on the team changes this one person, which is the only way besides
  # a sign-up form to resubscribe them. Whoever they take off gets a date, so
  # that a later sync leaves them off (see Subscribers::Sync).
  def update_by_hand(attributes = {})
    assign_attributes(attributes)
    self.unsubscribed_at = (Time.current unless self[:subscribed]) if subscribed_changed?
    save
  end

  # The subscriber with this email (any capitals); the oldest if there are
  # several, so a legacy row and a lowercase twin resolve the same way each time.
  def self.find_by_email(email)
    with_email(email).order(:id).first
  end

  # Quoted nodes skip the attribute's own type, which would normalize the
  # value (undoing the spelling) and encrypt it a second time.
  def self.stored_email_in(spellings)
    type = type_for_attribute("email").cast_type
    values = (spellings + spellings.map { |spelling| type.serialize(spelling) }).uniq
    arel_table[:email].in(values.map { |value| Arel::Nodes::Quoted.new(value) })
  end

  def self.sample_email = stored_email_in(SAMPLE_EMAILS)

  def sample? = SAMPLE_IDS.include?(external_id) && SAMPLE_EMAILS.include?(email)

  # The spellings an address may be stored under: lowercase, as typed, upper
  # case, and the capitalizations a person types (`Jane@Example.com`,
  # `Jane.Doe@Example.com`). A row saved before emails were lowercased can only
  # be matched on its exact spelling, and enumerating every mix of capitals is
  # not possible, so an address stored like `jAnE@example.com` isn't found.
  def self.email_spellings(email)
    typed = email.to_s.strip
    return [] if typed.empty?

    local, domain = typed.downcase.split("@", 2)
    return [typed, typed.downcase].uniq if domain.nil?

    locals = [local, local.upcase, local.capitalize, local.gsub(/[a-z]+/, &:capitalize)]
    domains = [domain, domain.upcase, domain.capitalize, domain.gsub(/[a-z]+/, &:capitalize)]
    (locals.product(domains).map { |l, d| "#{l}@#{d}" } + [typed]).uniq
  end

  # 🚅 add methods above.

  private

  # Derive the email's domain into a plaintext, indexable column so segments
  # can filter by domain (e.g. everyone @acme.com) without decrypting the
  # `email` column. The full address stays encrypted (deterministic); only the
  # lower-stakes domain part is materialized for querying. Runs on every save
  # so it tracks email changes.
  def set_email_domain
    self.email_domain = email.to_s.split("@", 2)[1]&.downcase
  end

  # A new row for an address the team already holds as unsubscribed starts
  # unsubscribed too, even when the caller sent `subscribed: true`. One person
  # can end up with several rows (a CSV import by email, then a source-app sync
  # by external_id), and campaigns mail any row that is subscribed, so a fresh
  # row would otherwise undo their unsubscribe. Rows that exist are up to
  # Subscribers::Sync and `update_by_hand`.
  #
  # Read from the existing rows rather than a separate opt-out list, so the
  # fact goes away if every unsubscribed row for the address is deleted.
  def keep_address_unsubscribed
    # The column, not Mailkick's subscribed?(list).
    return unless self[:subscribed]
    return if team_id.nil? || email.blank?

    opted_out = Subscriber.where(team_id: team_id).with_email(email).unsubscribed
    return unless opted_out.exists?

    self.subscribed = false
    self.unsubscribed_at ||= opted_out.minimum(:unsubscribed_at)
  end
end
