class User < ApplicationRecord
  include Users::Base
  include Roles::User
  include Users::Deletion

  # 🚅 add concerns above.

  # 🚅 add belongs_to associations above.

  has_many :chats, dependent: :destroy
  # 🚅 add has_many associations above.

  # 🚅 add oauth providers above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  # 🚅 add validations above.

  # A changed address has to be verified again.
  before_save :clear_email_verification, if: -> { persisted? && will_save_change_to_email? }
  after_commit :deliver_email_verification, on: [:create, :update], if: :email_verification_needed?
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  EMAIL_VERIFICATION_EXPIRES_IN = 2.days

  # The token covers the address and the verification time, so a link
  # stops working once it has been used or once the email changes.
  generates_token_for :email_verification, expires_in: EMAIL_VERIFICATION_EXPIRES_IN do
    [email, email_verified_at&.to_i]
  end

  # Only the emailed link (EmailVerificationsController), the
  # users:verify_email rake task and the column's migration backfill set
  # this. The writer is private so no form, API, MCP tool or Avo field can
  # mass-assign it (assigning it raises ActiveModel::UnknownAttributeError).
  private def email_verified_at=(value)
    write_attribute(:email_verified_at, value)
  end

  def email_verified?
    email_verified_at.present?
  end

  # Verifies the address only if the row still holds the email this record
  # was loaded with, so a concurrent email change can't inherit the flag.
  # Returns true when it verified.
  def verify_email!
    now = Time.current
    verified = User.where(id: id, email: email_in_database, email_verified_at: nil)
      .update_all(email_verified_at: now, updated_at: now) == 1
    reload
    verified
  end

  def email_verification_token
    generate_token_for(:email_verification)
  end

  # BulletTrain matches DEVELOPER_EMAILS against the stored email
  # (email_was). Also require that the stored address is verified and the
  # record isn't mid-change, so an unverified signup on an operator address
  # gets no operator access.
  def developer?
    return false if email_verified_at_in_database.blank?
    return false if will_save_change_to_email?
    super
  end

  # 🚅 add methods above.

  private

  def clear_email_verification
    self.email_verified_at = nil
    # Write the NULL even when this copy already had nil, in case the row
    # was verified after it was loaded.
    email_verified_at_will_change!
  end

  def email_verification_needed?
    email_verified_at.nil? && saved_change_to_email? && !email_is_oauth_placeholder?
  end

  def deliver_email_verification
    EmailVerificationMailer.verify(self).deliver_later
  end
end
