require "application_system_test_case"

class SequenceFormTest < ApplicationSystemTestCase
  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    @team.update!(sequences_enabled: true)
    @segment = create(:segment, team: @team, name: "Customers")
    login_as(@user, scope: :user)
  end

  test "it shows only what the chosen trigger needs" do
    visit new_account_team_sequence_path(@team)
    assert_field "Event name"
    assert_no_field "Trigger segment"

    select "Signs up with a form", from: "Trigger"
    assert_text "Pick this sequence on the sign-up form."
    assert_no_field "Event name"
    assert_no_field "Trigger segment"

    select "Enters a segment", from: "Trigger"
    assert_no_field "Event name"
    fill_in "Name", with: "Customers"
    click_on "Create sequence"
    # Sent back for the missing segment, with the field still there.
    assert_text "Trigger segment can't be blank"
    select "Customers", from: "Trigger segment"
    click_on "Create sequence"
    assert_text "Add the first email"
    sequence = @team.sequences.sole
    assert_equal ["segment", @segment], [sequence.trigger_type, sequence.trigger_segment]
  end
end
