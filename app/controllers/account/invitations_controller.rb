class Account::InvitationsController < Account::ApplicationController
  include Account::Invitations::ControllerBase

  # Having the link is not enough: the account that accepts has to be the one
  # the invitation was sent to, or the roles chosen for the invitee would go to
  # whoever holds the link.
  before_action :require_invited_account, only: :accept

  private

  def require_invited_account
    return unless current_user

    invitation = Invitation.find_by(uuid: session[:invitation_uuid] || params[:id])
    return if invitation.nil? || invitation.is_for?(current_user)

    redirect_to account_dashboard_path, alert: t("invitations.notifications.wrong_account", default: "This invitation was sent to a different email address. Sign in with the address it was sent to.")
  end

  def permitted_membership_fields
    # We render app/views/account/memberships/_attributes.html.erb on the Invitation form
    # so by default we permit all of the fields that the MembershipController permits. If
    # you want more control you can remove the following line and then return an array of
    # membership attributes that you want to allow at the time of iniviation. For example:
    # [ :description ]
    Account::MembershipsController.new.send(:permitted_fields)
  end
end
