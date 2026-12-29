class Invitation < ApplicationRecord
  include Invitations::Base

  # 🚅 add concerns above.

  # Who it's from, or nil when they're gone and there was no admin to take over.
  belongs_to :inviter, class_name: "Membership", foreign_key: :from_membership_id, optional: true
  # 🚅 add belongs_to associations above.

  # 🚅 add has_many associations above.

  # 🚅 add oauth providers above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  # 🚅 add validations above.

  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  # From the team when the inviter is gone: Bullet Train's email and page need
  # someone with a name.
  def from_membership
    super || (Membership.new(user_first_name: team.name) if persisted?)
  end
  # 🚅 add methods above.
end
