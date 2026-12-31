require "application_system_test_case"

class TeamDeletionStatusTest < ApplicationSystemTestCase
  test "the team list shows a delete in progress, then how it ended, without a refresh" do
    user = create(:onboarded_user)
    bakery = create(:team, name: "Busy Bakery", deletion_requested_at: Time.current)
    florist = create(:team, name: "Slow Florist", deletion_requested_at: Time.current)
    [bakery, florist].each { |team| create(:membership, team: team, user: user, role_ids: [Role.admin.id]) }
    login_as(user, scope: :user)

    visit account_teams_path
    assert_text(/busy bakery/i)
    assert_text I18n.t("account.teams.deletion.in_progress"), count: 2

    bakery.destroy!
    florist.update!(deletion_error: "Stripe is down.")

    assert_no_text(/busy bakery/i, wait: 15)
    assert_text "Stripe is down."
    assert_no_text I18n.t("account.teams.deletion.in_progress")
  end

  test "the dialog's button has the name of the link that opened it" do
    user = create(:onboarded_user)
    login_as(user, scope: :user)
    visit edit_account_team_path(user.current_team)
    name = I18n.t("account.teams.buttons.destroy")
    click_link name
    within("#turbo-confirm.is-destructive") do
      assert_button name
      click_on "Cancel"
    end
    assert Team.exists?(user.current_team.id)
  end
end
