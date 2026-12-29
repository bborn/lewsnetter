require "test_helper"

class Account::Campaigns::EditorsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
    @campaign = @team.campaigns.create!(subject: "Bowls", body_blocks: JSON.parse(file_fixture("email_blocks/shop.json").read))
  end

  def page_data = JSON.parse(css_select("#email-editor-data").first.text)

  def save(campaign = @campaign, revision: EmailBlocks::Autosave.revision(campaign.reload), **changes)
    content = {subject: campaign.subject, preheader: campaign.preheader, body_blocks: campaign.body_blocks}.merge(changes)
    patch editor_account_campaign_url(campaign), params: {revision: revision, **content}, as: :json
  end

  def blocks(text)
    @campaign.body_blocks.deep_dup.tap { |doc| doc["blocks"].find { |b| b["type"] == "heading" }["props"]["text"] = text }
  end

  test "everything 404s while the team's switch is off" do
    @team.update!(email_builder_enabled: false)

    get editor_account_campaign_url(@campaign)
    assert_response :not_found
    sign_in @user
    save(subject: "Changed")
    assert_response :not_found
    sign_in @user
    assert_no_difference("Campaign.count") { post editor_account_team_campaigns_url(@team) }
    assert_response :not_found
    assert_equal "Bowls", @campaign.reload.subject
  end

  test "another team's email can't be opened or saved" do
    other = FactoryBot.create(:onboarded_user).current_team
    other.update!(email_builder_enabled: true)
    theirs = other.campaigns.create!(subject: "Private", body_blocks: @campaign.body_blocks)

    get editor_account_campaign_url(theirs)
    refute_equal 200, response.status
    refute_includes response.body, "Private"
    sign_in @user
    save(theirs, subject: "Taken over")
    refute_equal 200, response.status
    sign_in @user
    assert_no_difference("Campaign.count") { post editor_account_team_campaigns_url(other) }
    assert_equal "Private", theirs.reload.subject
  end

  test "someone who may only read campaigns can't open or save" do
    FactoryBot.create(:membership, team: @team, user: FactoryBot.create(:onboarded_user), role_ids: ["admin"])
    @user.memberships.find_by(team: @team).update!(role_ids: [])

    get editor_account_campaign_url(@campaign)
    refute_equal 200, response.status
    sign_in @user
    save(subject: "Changed")
    refute_equal 200, response.status
    assert_equal "Bowls", @campaign.reload.subject
  end

  test "a new email opens in the editor without a subject" do
    assert_difference("@team.campaigns.count") { post editor_account_team_campaigns_url(@team) }
    campaign = @team.campaigns.order(:id).last
    assert_redirected_to editor_account_campaign_url(campaign)

    follow_redirect!
    assert_response :ok
    assert_equal EmailBlocks.starter, page_data["email"]["body_blocks"]
    assert_equal "", page_data["email"]["subject"]

    assert_includes CampaignSendCheck.new(campaign).problem, "No subject"
    refute campaign.update(status: "scheduled", scheduled_for: 1.day.from_now)
    get account_team_campaigns_url(@team)
    assert_select "a[href=?]", account_campaign_path(campaign), text: "(no subject yet)"
  end

  test "the page carries people to view the email as, without their unsubscribe links" do
    @team.subscribers.create!(email: "ada@example.com", name: "Ada </script><script>alert(1)</script>", external_id: "a1", subscribed: true,
      custom_attributes: {"plan" => "Pro", "address" => {"city" => "Duluth"}, "seats" => 0, "unsubscribe_url" => "https://old.example"})
    @team.subscribers.create!(email: "gone@example.com", name: "Gone", external_id: "g1", subscribed: false)

    get editor_account_campaign_url(@campaign)

    refute_includes response.body, "<script>alert(1)"
    people = page_data["people"]
    assert_equal ["Ada </script><script>alert(1)</script>", "Someone with no details on file"], people.pluck("label")
    ada = people.first["values"]
    assert_equal ["Ada", "Pro", "Pro", "Duluth", "0"], ada.values_at("first_name", "plan", "custom_data.plan", "address.city", "seats")
    refute people.to_s.include?("unsubscribe")
  end

  test "saving keeps the email exactly, empty columns and all" do
    doc = blocks("New words")
    doc["blocks"] << {"id" => "cols", "type" => "columns", "props" => {}, "style" => {}, "mobile" => {}, "columns" => [[], []]}

    save(subject: "Fresh", preheader: "Look", body_blocks: doc)

    assert_response :ok
    @campaign.reload
    assert_equal doc, @campaign.body_blocks
    assert_equal ["Fresh", "Look"], [@campaign.subject, @campaign.preheader]
    assert_equal EmailBlocks::Autosave.revision(@campaign), response.parsed_body["revision"]

    save(revision: response.parsed_body["revision"], subject: "Fresher")
    assert_response :ok
  end

  test "a save from an old version changes nothing and returns the newer email" do
    old = EmailBlocks::Autosave.revision(@campaign)
    save(subject: "Second")
    assert_response :ok

    save(revision: old, subject: "Third")

    assert_response :conflict
    assert_equal "Second", @campaign.reload.subject
    body = response.parsed_body
    assert_equal "Second", body["email"]["subject"]
    assert_equal EmailBlocks::Autosave.revision(@campaign), body["email"]["revision"]
    assert_equal ["you", true], [body["by"], body["editable"]]
  end

  test "blocks the rules refuse aren't saved, and it says why" do
    save(body_blocks: blocks("Hi {% if first_name %}"))
    assert_response :unprocessable_entity
    assert_match(/\Aheading b\w+: /, response.parsed_body["errors"].first)

    save(body_blocks: "nonsense")
    assert_response :unprocessable_entity
    assert_equal "The blue bowls are back", @campaign.reload.body_blocks["blocks"].find { |b| b["type"] == "heading" }["props"]["text"]
  end

  test "an email that is going out can't be changed" do
    revision = EmailBlocks::Autosave.revision(@campaign)
    @campaign.update_columns(status: "sending")

    get editor_account_campaign_url(@campaign)
    assert_redirected_to account_campaign_url(@campaign)
    save(revision: revision, subject: "Too late")
    assert_response :unprocessable_entity
    assert response.parsed_body["locked"]
    assert_equal "Bowls", @campaign.reload.subject
  end

  test "a spell of typing is one row of history" do
    assert_difference("@campaign.versions.count", 1) do
      %w[A Ab Abc].each { |subject| save(subject: subject) }
    end
    assert_equal ["Bowls", "Abc"], @campaign.versions.last.changeset["subject"]

    travel(EmailBlocks::Autosave::WINDOW + 1.minute) do
      sign_in @user
      assert_difference("@campaign.versions.count", 1) { save(subject: "Abcd") }
      assert_equal ["Abc", "Abcd"], @campaign.versions.last.changeset["subject"]
    end
  end

  test "autosave never folds into a change made elsewhere" do
    PaperTrail.request(whodunnit: @user.id.to_s) { @campaign.update!(scheduled_for: 1.day.from_now) }
    assert_difference("@campaign.versions.count", 1) { save(subject: "Mine") }
  end

  test "campaign pages lead to the editor for emails made of blocks" do
    get account_campaign_url(@campaign)
    assert_select "a[href=?]", editor_account_campaign_path(@campaign), text: "Edit email"

    get edit_account_campaign_url(@campaign)
    assert_select "[name=?]", "campaign[segment_id]"
    assert_select "[name=?]", "campaign[sender_address_id]"
    assert_select "[name=?]", "campaign[body_markdown]", count: 0
    assert_select "[name=?]", "campaign[subject]", count: 0

    get account_team_campaigns_url(@team)
    assert_select "form[action=?]", editor_account_team_campaigns_path(@team)
    assert_select "tr a[href=?]", editor_account_campaign_path(@campaign)
  end

  test "a test send answers the editor in place" do
    post test_send_account_campaign_url(@campaign), as: :json
    assert_includes response.parsed_body["message"], (response.successful? ? "Test email sent to #{@user.email}" : "Test send failed")
    assert_nil flash[:notice]
  end
end
