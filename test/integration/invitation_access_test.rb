require "test_helper"

class InvitationAccessTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @admin = create(:onboarded_user)
    @team = @admin.current_team
    @admin_membership = @admin.memberships.find_by!(team: @team)
    @member = create(:onboarded_user)
    @team.memberships.create!(user: @member, role_ids: [])
    @member.update!(current_team: @team)

    @invitation = Invitation.create!(
      team: @team, from_membership: @admin_membership, email: "future-admin@example.com",
      membership: Membership.new(team: @team, user_email: "future-admin@example.com", role_ids: [Role.admin.id])
    )
    @outsider = create(:onboarded_user)
  end

  test "setup: the member really has no admin rights and the invitation grants admin" do
    assert_not @member.memberships.find_by(team: @team).admin?
    assert @invitation.membership.admin?
  end

  test "a team member without admin rights is not shown a pending invitation's accept token" do
    sign_in @member
    get account_team_memberships_path(@team)
    assert_response :success
    assert_not_includes response.body, @invitation.uuid
  end

  test "an admin can still see the resend button and open the invite form" do
    sign_in @admin
    get account_team_memberships_path(@team)
    assert_response :success
    assert_includes response.body, resend_account_invitation_path(@invitation.uuid)

    get new_account_team_invitation_path(@team)
    assert_response :success
  end

  test "a team member without admin rights cannot read invitations" do
    ability = Ability.new(@member)
    assert ability.cannot?(:read, @invitation)
    assert ability.cannot?(:create, Invitation.new(team: @team))
    assert ability.cannot?(:destroy, @invitation)
  end

  test "someone else signed in cannot take over an invitation addressed to another email" do
    sign_in @outsider
    post accept_account_invitation_path(@invitation.uuid)

    assert_not @outsider.reload.memberships.exists?(team_id: @team.id)
    assert Invitation.exists?(@invitation.id)
  end

  test "the person the invitation is for can accept it" do
    invitee = create(:onboarded_user, email: "future-admin@example.com")
    sign_in invitee
    post accept_account_invitation_path(@invitation.uuid)

    assert invitee.reload.memberships.exists?(team_id: @team.id)
    assert_not Invitation.exists?(@invitation.id)
  end

  test "someone signed in with another address is told which address the invitation is for and gets no accept form" do
    sign_in @outsider
    get account_invitation_path(@invitation.uuid)

    assert_response :success
    assert_includes response.body, "future-admin@example.com"
    assert_includes response.body, destroy_user_session_path
    assert_not_includes response.body, accept_account_invitation_path(@invitation.uuid)
  end

  test "the person the invitation is for sees the accept button" do
    sign_in create(:onboarded_user, email: "future-admin@example.com")
    get account_invitation_path(@invitation.uuid)

    assert_response :success
    assert_includes response.body, accept_account_invitation_path(@invitation.uuid)
  end

  test "a signed-out visitor is still sent to sign in rather than shown the page" do
    get account_invitation_path(@invitation.uuid)

    assert_response :redirect
    assert_not_includes response.body, accept_account_invitation_path(@invitation.uuid)
  end

  test "the inviter's name is escaped on the invitation page" do
    @admin.update!(first_name: "<img src=x onerror=alert(1)>")
    sign_in @outsider
    get account_invitation_path(@invitation.uuid)

    assert_response :success
    assert_includes response.body, "&lt;img src=x onerror=alert(1)&gt;"
    assert_not_includes response.body, "<img src=x"
  end

  test "the invitation email escapes the inviter's name" do
    @admin.update!(first_name: "<img src=x onerror=alert(1)>")
    mail = UserMailer.invited(@invitation.uuid)
    body = mail.html_part ? mail.html_part.body.to_s : mail.body.to_s

    assert_includes body, "&lt;img src=x onerror=alert(1)&gt;"
    assert_not_includes body, "<img src=x"
  end
end
