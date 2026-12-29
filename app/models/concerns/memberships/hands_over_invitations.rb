# What a membership leaves behind for the people it invited.
module Memberships::HandsOverInvitations
  extend ActiveSupport::Concern

  included do
    # The database refuses to delete a membership that others point at.
    has_many :added_memberships, class_name: "Membership", foreign_key: :added_by_id, inverse_of: :added_by, dependent: :nullify

    # An invitation names the person it's from, in the email and on its page.
    # Without another admin it's from the team (Invitation#from_membership).
    before_destroy do
      heir = team.billing_admins.find { |admin| admin != self }
      Invitation.where(from_membership_id: id).update_all(from_membership_id: heir&.id)
    end
  end
end
