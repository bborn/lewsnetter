require "test_helper"

# A list with nothing in it says so to everyone. Only someone who may add to it
# gets the button.
class Account::EmptyListsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  def lists
    {
      account_team_campaigns_path(@team) => ["No campaigns yet", new_editor_account_team_campaigns_path(@team)],
      account_team_segments_path(@team) => ["No segments yet", new_account_team_segment_path(@team)],
      account_team_subscribers_path(@team) => ["No subscribers yet", new_account_team_subscriber_path(@team)],
      account_team_subscribers_imports_path(@team) => ["No imports yet", new_account_team_subscribers_import_path(@team)],
      account_team_email_templates_path(@team) => ["No templates yet", new_account_team_email_template_path(@team)],
      account_team_sender_addresses_path(@team) => ["No sender addresses yet", new_account_team_sender_address_path(@team)]
    }
  end

  test "an admin sees that the list is empty, and a button to add to it" do
    lists.each do |path, (words, add)|
      get path
      assert_select "h3", words
      assert_select "a[href=?], form[action=?]", add, add
    end
  end

  test "someone who may only look sees that it is empty, and no button" do
    other = FactoryBot.create(:onboarded_user)
    @team.memberships.create!(user: other, user_email: other.email, role_ids: ["admin"])
    @team.memberships.find_by!(user: @user).update!(role_ids: [])
    lists.each do |path, (words, add)|
      get path
      assert_select "h3", words
      assert_select "a[href=?], form[action=?]", add, add, count: 0
    end
  end
end
