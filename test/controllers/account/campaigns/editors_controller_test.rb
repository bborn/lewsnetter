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

  test "with the team's switch off, the emails it has still open and save, and no new one starts" do
    @team.update!(email_builder_enabled: false)

    get editor_account_campaign_url(@campaign)
    assert_response :ok
    save(subject: "Changed")
    assert_response :ok
    assert_equal "Changed", @campaign.reload.subject
    post editor_chat_account_campaign_url(@campaign)
    assert_response :created
    assert_no_difference("Campaign.count") { post editor_account_team_campaigns_url(@team) }
    assert_response :not_found
    get new_editor_account_team_campaigns_url(@team)
    assert_response :not_found
    [editor_template_account_team_campaigns_url(@team, "festival"), editor_template_email_account_team_campaigns_url(@team, "festival")].each do |url|
      get url
      assert_response :not_found
    end
  end

  # Every way in, by someone who may not. A refused request also signs them out.
  def assert_shut_out(campaign, answers)
    before = campaign.reload.attributes
    requests = {
      open: -> { get editor_account_campaign_url(campaign) },
      people: -> { get editor_people_account_campaign_url(campaign) },
      email: -> { get editor_email_account_campaign_url(campaign) },
      chat: -> { get editor_chat_account_campaign_url(campaign) },
      start_chat: -> { post editor_chat_account_campaign_url(campaign) },
      save: -> { save(campaign, subject: "Taken over", preheader: "Taken over") },
      create: -> { post editor_account_team_campaigns_url(campaign.team) },
      gallery: -> { get new_editor_account_team_campaigns_url(campaign.team) },
      template: -> { get editor_template_account_team_campaigns_url(campaign.team, "festival") },
      template_email: -> { get editor_template_email_account_team_campaigns_url(campaign.team, "festival") }
    }
    requests.each do |name, request|
      sign_in @user
      assert_no_difference(["Campaign.count", "Chat.count", "PaperTrail::Version.count"], name) { request.call }
      assert_equal answers.fetch(name), response.status, name
      assert_redirected_to account_teams_url if response.redirect?
      refute_includes response.body, campaign.subject, name
    end
    assert_equal before, campaign.reload.attributes
  end

  test "the page carries the saved brand kit, and the way to change it only for who may" do
    @team.create_brand_kit!(name: "Northlight", look: {"colors" => {"primary" => "#7c2d12"}})
    get editor_account_campaign_url(@campaign)
    assert_equal ["Northlight", {"primary" => "#7c2d12"}, 0], [page_data.dig("brand", "name"), page_data.dig("brand", "colors"), page_data.dig("kit", "lock_version")]
    assert_equal account_team_brand_path(@team), page_data.dig("urls", "brand")
  end

  test "another team's email can't be opened or saved" do
    other = FactoryBot.create(:onboarded_user).current_team
    other.update!(email_builder_enabled: true)
    assert_shut_out other.campaigns.create!(subject: "Theirs #{SecureRandom.hex}", body_blocks: @campaign.body_blocks), {open: 302, people: 302, email: 302, chat: 302, start_chat: 302, save: 406, create: 404, gallery: 404, template: 404, template_email: 404}
  end

  test "someone who may only read campaigns can't open, save or create" do
    FactoryBot.create(:membership, team: @team, user: FactoryBot.create(:onboarded_user), role_ids: ["admin"])
    @user.memberships.find_by(team: @team).update!(role_ids: [])
    get account_campaign_url(@campaign)
    assert_response :ok

    assert_shut_out @campaign, {open: 302, people: 302, email: 302, chat: 302, start_chat: 302, save: 406, create: 302, gallery: 302, template: 302, template_email: 302}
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

  test "a new email starts from a template, the last email or nothing" do
    get new_editor_account_team_campaigns_url(@team)
    assert_response :ok
    assert_select "iframe", EmailBlocks::Library.all.size
    assert_select "button[aria-label=?]", "Start from a copy of your last email, Bowls"

    get new_editor_account_team_campaigns_url(@team, purpose: "sale", for: "shop")
    assert_equal ["Sale", "Sale, in words", "Last day"], css_select("iframe").pluck("title")
    get new_editor_account_team_campaigns_url(@team, purpose: "welcome", for: "tourism")
    assert_select "iframe", 0
    assert_select "a", text: "Show them all"

    assert_difference({"@team.campaigns.count" => 1, "@team.email_images.count" => 1}) { post editor_account_team_campaigns_url(@team, template: "festival") }
    assert_equal "festival.png", @team.email_images.last.original_filename
    assert_difference("@team.campaigns.count") { post editor_account_team_campaigns_url(@team, from: @campaign.id) }
    copy = @team.campaigns.order(:id).last
    assert_equal ["Bowls", @campaign.body_blocks, "draft"], [copy.subject, copy.body_blocks, copy.status]
  end

  test "nothing starts from another team's email or a template that isn't there" do
    other = FactoryBot.create(:onboarded_user).current_team
    theirs = other.campaigns.create!(subject: "Theirs", body_blocks: @campaign.body_blocks)
    assert_no_difference("Campaign.count") do
      post editor_account_team_campaigns_url(@team, from: theirs.id)
      assert_response :not_found
      sign_in @user
      post editor_account_team_campaigns_url(@team, template: "../../config/database")
      assert_response :not_found
    end
  end

  test "a template's preview is a page of its own that can't run scripts" do
    get editor_template_email_account_team_campaigns_url(@team, "festival")
    assert_response :ok
    assert_equal "sandbox allow-same-origin; frame-ancestors 'self'", response.headers["Content-Security-Policy"]
    assert_includes response.body, "The Apple Fair is back"
    get editor_template_email_account_team_campaigns_url(@team, "festival"), headers: {"If-None-Match" => response.headers["ETag"]}
    assert_response :not_modified

    get editor_template_account_team_campaigns_url(@team, "festival")
    assert_select "iframe", 2
    assert_select "iframe[sandbox=allow-same-origin]", 2
    assert_select "form input[name=template][value=festival]"
  end

  test "the page carries people to view the email as, without their unsubscribe links" do
    @team.subscribers.create!(email: "ada@example.com", name: "Ada </script><script>alert(1)</script>", external_id: "a1", subscribed: true,
      custom_attributes: {"plan" => "Pro", "address" => {"city" => "Duluth"}, "seats" => 0, "unsubscribe_url" => "https://old.example"})
    @team.subscribers.create!(email: "gone@example.com", name: "Gone", external_id: "g1", subscribed: false)

    get editor_account_campaign_url(@campaign)

    refute_includes response.body, "<script>alert(1)"
    people = page_data["people"]
    assert_equal ["Ada </script><script>alert(1)</script>", "Someone with no details on file"], people.pluck("label")
    refute_includes response.body, "Duluth"
    assert_equal ["first_name"], people.flat_map { |person| person["values"].keys }.uniq
    assert_equal ["first_name"], page_data["tags"]

    get page_data["urls"]["people"]
    assert_response :ok
    people = response.parsed_body["people"]
    ada = people.first["values"]
    assert_equal ["Ada", "Pro", "Pro", "Duluth", "0"], ada.values_at("first_name", "plan", "custom_data.plan", "address.city", "seats")
    refute people.to_s.include?("unsubscribe")
  end

  test "saving keeps the email exactly, empty columns and all" do
    doc = blocks("New words")
    doc["blocks"].insert(-2, {"id" => "cols", "type" => "columns", "props" => {}, "style" => {}, "mobile" => {}, "columns" => [[], []]})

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

  test "changing a scheduled email makes it a draft, and the editor hears of it" do
    @campaign.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    get editor_account_campaign_url(@campaign)
    assert_equal ["scheduled", @campaign.scheduled_for.iso8601], page_data.values_at("status", "scheduledFor")

    save(subject: "Changed")
    assert_response :ok
    assert_equal ["draft", nil, @campaign.scheduled_for.iso8601], response.parsed_body.values_at("status", "scheduledFor", "offSchedule")
    assert_equal "draft", @campaign.reload.status

    save(subject: "Changed again")
    assert_nil response.parsed_body.fetch("offSchedule")

    save(subject: "Late", revision: "old")
    assert_response :conflict
    assert_equal "draft", response.parsed_body["status"]
  end

  test "looking at the email as someone fills in the tags that start with subscriber, like the sent email" do
    person = @team.subscribers.create!(email: "alice@example.com", name: "Alice Smith", external_id: "a-1", subscribed: true, custom_attributes: {"town" => "Duluth"})
    names = %w[name first_name last_name email external_id attributes.town].map { |name| "subscriber.#{name}" }
    @campaign.update!(body_blocks: blocks(names.map { |name| "{{ #{name} }}" }.join(", ")))
    sent = CampaignRenderer.new(campaign: @campaign, subscriber: person).call.html

    get editor_account_campaign_url(@campaign)
    values = page_data["people"].first["values"]
    assert_equal ["Alice Smith", "Alice", "Smith", "alice@example.com", "a-1", "Duluth"], values.values_at(*names)
    assert_includes sent, values.values_at(*names).join(", ")
    assert_empty page_data["people"].last["values"].values_at(*(names - ["subscriber.email"])).compact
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

  test "a team's first email starts in the editor, from every page that offers one" do
    @team.campaigns.destroy_all
    [account_team_campaigns_url(@team), account_team_url(@team)].each do |page|
      get page
      assert_select "a[href=?]", new_editor_account_team_campaigns_path(@team), {count: 1}, page
    end
    @team.update!(email_builder_enabled: false)
    [account_team_campaigns_url(@team), account_team_url(@team)].each do |page|
      get page
      assert_select "a[href=?]", new_editor_account_team_campaigns_path(@team), {count: 0}, page
      assert_select "a[href=?]", new_account_team_campaign_path(@team)
    end
  end

  test "campaign pages lead to the editor for emails made of blocks" do
    get account_campaign_url(@campaign)
    refute_match(/template/i, css_select(".campaign-show-hero, .campaign-show-meta").text)
    assert_select "a[href=?]", editor_account_campaign_path(@campaign), text: "Edit email"

    get edit_account_campaign_url(@campaign)
    assert_select "[name=?]", "campaign[segment_id]"
    assert_select "[name=?]", "campaign[sender_address_id]"
    assert_select "[name=?]", "campaign[body_markdown]", count: 0
    assert_select "[name=?]", "campaign[subject]", count: 0

    get account_team_campaigns_url(@team)
    assert_select "a[href=?]", new_editor_account_team_campaigns_path(@team), text: "New email", count: 1
    assert_select "a[href=?]", new_account_team_campaign_path(@team), text: "Write in Markdown", count: 1
    assert_select "tr a[href=?]", editor_account_campaign_path(@campaign)
  end

  test "with the team's switch off, the ways to its emails show, and none to a new one" do
    @team.update!(email_builder_enabled: false)

    [account_campaign_url(@campaign), edit_account_campaign_url(@campaign), account_team_campaigns_url(@team)].each do |page|
      get page
      assert_response :ok
      assert_select "a[href=?]", editor_account_campaign_path(@campaign)
      assert_select "a[href=?]", new_editor_account_team_campaigns_path(@team), count: 0
    end
    @team.campaigns.destroy_all
    get account_team_campaigns_url(@team)
    refute_includes response.body, "/editor", "the empty list"
  end

  test "a test send answers the editor in place" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    @campaign.update!(sender_address: @team.sender_addresses.create!(email: "hello@example.com", verified: true))
    post test_send_account_campaign_url(@campaign), as: :json
    assert_response :ok
    assert_match(/\ATest email sent to #{Regexp.escape(@user.email)}\./, response.parsed_body["message"])

    Suppression.suppress(team: @team, email: @user.email, reason: "manual")
    post test_send_account_campaign_url(@campaign), as: :json
    assert_response :unprocessable_entity
    assert_equal "Test send failed: #{@user.email} is on this team's suppression list.", response.parsed_body["message"]
    assert_nil flash[:notice]
  ensure
    Rails.application.config.ses_client = original
  end

  # SQLite has one writer, so waiting for Node inside a transaction would make
  # every other write in the app wait too.
  test "the compiler is never asked while the database is locked" do
    outside = Campaign.connection.open_transactions
    depths = []
    worker = EmailBlocks::Worker.instance
    worker.define_singleton_method(:call) do |request|
      depths << Campaign.connection.open_transactions
      super(request)
    end

    save(body_blocks: blocks("Fresh words #{SecureRandom.hex}"))
    assert_response :ok
    save(body_blocks: blocks("Refused {% if #{SecureRandom.hex} %}"))
    assert_response :unprocessable_entity
    @team.update!(name: "Never seen #{SecureRandom.hex}")
    assert_difference("Campaign.count") { post editor_account_team_campaigns_url(@team) }

    assert_equal [outside] * 3, depths
  ensure
    worker.singleton_class.remove_method(:call)
  end

  test "the subject and preview text have a longest length" do
    save(subject: "s" * 10_000, preheader: "p" * 10_000)
    assert_response :ok

    {subject: "Subject", preheader: "Preheader"}.each do |field, label|
      save(field => "x" * 10_001)
      assert_response :unprocessable_entity
      assert_equal ["#{label} is too long (maximum is 10000 characters)"], response.parsed_body["errors"]
    end
    assert_equal ["s" * 10_000, "p" * 10_000], [@campaign.reload.subject, @campaign.preheader]
  end

  test "a conversation is the person's own, and starting over makes a new one" do
    get editor_chat_account_campaign_url(@campaign)
    assert_equal({"id" => nil, "items" => [], "running" => false}, response.parsed_body)

    model = RubyLLM::ActiveRecord::Model.create!(model_id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", provider: "anthropic")
    colleague = FactoryBot.create(:onboarded_user)
    theirs = @campaign.chats.create!(team: @team, user: colleague, model: model)
    theirs.messages.create!(role: "user", content: "Private")
    mine = @campaign.chats.create!(team: @team, user: @user, model: model)
    mine.messages.create!(role: "user", content: "Shorter#{EmailBlocks::EditorChat::CONTEXT}{}")
    mine.messages.create!(role: "assistant", content: "Done.")

    get editor_chat_account_campaign_url(@campaign)
    assert_equal mine.id, response.parsed_body["id"]
    assert_equal [%w[you Shorter], %w[agent Done.]], response.parsed_body["items"].map { |item| item.values_at("who", "text") }

    with_llm_key { post editor_chat_account_campaign_url(@campaign) }
    assert_response :created
    assert_not_equal mine.id, response.parsed_body["id"]
    assert_empty response.parsed_body["items"]

    get account_team_chats_url(@team)
    refute_includes response.body, account_chat_path(mine)
    get account_chat_url(mine)
    assert_redirected_to editor_account_campaign_path(@campaign)
    assert_difference("Chat.count", -3) { @campaign.destroy! }
  end

  test "a save that meets newer versions says who made them, and an agent only when no person did" do
    ruth = FactoryBot.create(:user, first_name: "Ruth", last_name: "Okafor")
    mine = EmailBlocks::Autosave.revision(@campaign)
    since = lambda do |revision|
      save(subject: "Mine", revision: revision)
      assert_response :conflict
      answer = response.parsed_body.values_at("agent", "by")
      get editor_email_account_campaign_url(@campaign, since: revision)
      assert_equal answer, response.parsed_body.values_at("agent", "by")
      answer
    end

    @campaign.update!(body_blocks: blocks("By an agent"))
    assert_equal [true, nil], since.call(mine)

    ruths = EmailBlocks::Autosave.revision(@campaign.reload)
    PaperTrail.request(whodunnit: ruth.id) { @campaign.update!(body_blocks: blocks("By Ruth"), preheader: "Ruth's") }
    assert_equal [false, "Ruth Okafor"], since.call(mine)

    agents = EmailBlocks::Autosave.revision(@campaign.reload)
    @campaign.update!(body_blocks: blocks("By an agent again"))
    assert_equal [false, "Ruth Okafor"], since.call(mine), "an agent's save after hers doesn't hide it"
    assert_equal [false, "Ruth Okafor"], since.call(ruths)
    assert_equal [true, nil], since.call(agents)

    save(subject: "By me")
    assert_equal [false, "Ruth Okafor"], since.call(mine), "a colleague is named before me"
    assert_equal [false, "you"], since.call(agents)
  end

  test "changes that can't be traced count as a person's" do
    @campaign.update!(subject: "By an agent")
    save(subject: "Mine", revision: "unknown")
    assert_equal [false, nil], response.parsed_body.values_at("agent", "by")

    mine = EmailBlocks::Autosave.revision(@campaign.reload)
    @campaign.update!(subject: "By an agent, on a date", scheduled_for: 1.day.from_now)
    save(subject: "Mine", revision: mine)
    assert_equal [false, nil], response.parsed_body.values_at("agent", "by")

    get editor_email_account_campaign_url(@campaign)
    assert_equal [false, nil], response.parsed_body.values_at("agent", "by")
  end

  private

  def with_llm_key
    original = Llm::Configuration.singleton_class.instance_method(:current)
    Llm::Configuration.singleton_class.define_method(:current) { Llm::Configuration.new(credentials: {}, env: {"ANTHROPIC_API_KEY" => "test-key"}) }
    yield
  ensure
    Llm::Configuration.singleton_class.define_method(:current, original)
  end
end
