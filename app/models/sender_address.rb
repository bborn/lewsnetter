class SenderAddress < ApplicationRecord
  # 🚅 add concerns above.

  # 🚅 add attribute accessors above.

  belongs_to :team
  # 🚅 add belongs_to associations above.

  has_many :campaigns, dependent: :nullify
  has_many :sequences, dependent: :nullify
  has_many :signup_forms, dependent: :nullify
  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  validates :email, presence: true,
    format: {with: URI::MailTo::EMAIL_REGEXP, message: "must be a valid email address"}
  # Optional. Blank means "no Reply-To header": replies go to the From address.
  validates :reply_to, format: {with: URI::MailTo::EMAIL_REGEXP, message: "must be a valid email address"},
    allow_blank: true
  # 🚅 add validations above.

  before_validation :normalize_reply_to

  before_destroy :keep_while_in_use, prepend: true
  after_update { campaigns.cancel_automatic_resumes! if saved_changes.keys.intersect?(%w[email name reply_to]) }
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # The From address for SES sends. SES accepts only ASCII here, so any other
  # name is sent as RFC 2047 encoded words, which mail clients decode. An ASCII
  # name goes inside a quoted string, so a quote or backslash in it is escaped.
  # A line break becomes a space.
  def formatted_from_address
    return email if name.blank?

    display_name = name.gsub(/[\r\n]+/, " ")
    return "#{Mail::Encodings.b_value_encode(display_name, "UTF-8")} <#{email}>" unless display_name.ascii_only?

    %("#{display_name.gsub(/["\\]/) { |character| "\\#{character}" }}" <#{email}>)
  end

  # Addresses for the SES `reply_to_addresses` argument. Empty when no
  # Reply-To is set, so callers can splat it in only when present.
  def reply_to_addresses
    reply_to.present? ? [reply_to] : []
  end

  # 🚅 add methods above.

  private

  def normalize_reply_to
    self.reply_to = reply_to.to_s.strip.presence
  end

  def keep_while_in_use
    if campaigns.going_out.exists?
      errors.add(:base, "A scheduled or sending campaign uses this sender address. Cancel the schedule or wait for delivery to finish before deleting it.")
    elsif sequences.active.exists?
      errors.add(:base, "An active sequence uses this sender address. Pause the sequence or choose another sender before deleting it.")
    elsif signup_forms.published.exists?
      errors.add(:base, "A published sign-up form uses this sender address. Choose another sender for the form before deleting it.")
    else
      return
    end
    throw :abort
  end
end
