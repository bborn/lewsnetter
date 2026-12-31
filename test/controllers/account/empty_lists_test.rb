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

  test "an admin sees that the list is empty, and one button to add to it" do
    lists.each do |path, (words, add)|
      get path
      assert_select "h3", words
      assert_select "main a[href=?], main form[action=?]", add, add, count: 1
      assert_select "main a", text: "Back", count: 0
    end
  end

  test "a list has its title once, and Back is never the main button" do
    create_one_of_each
    lists.each_key do |path|
      get path
      title = css_select("h1").first.text.strip
      assert_select "h1, h2", {text: title, count: 1}, path
      assert_select "a.button-secondary", {text: "Back", count: 1}, path
    end
  end

  def create_one_of_each
    @team.campaigns.create!(subject: "Hello", body_markdown: "Hi")
    @team.segments.create!(name: "Everyone")
    @team.subscribers.create!(email: "ada@example.com", external_id: "a1", subscribed: true)
    @team.email_templates.create!(name: "Plain", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    FactoryBot.create(:sender_address, team: @team)
    Subscribers::Import.new(team: @team, status: "completed").save!(validate: false)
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
