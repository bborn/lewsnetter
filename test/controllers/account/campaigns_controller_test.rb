require "test_helper"

class Account::CampaignsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team

    @sender = @team.sender_addresses.create!(
      email: "from@example.com", name: "Sender", verified: true, ses_status: "verified"
    )
    @template = @team.email_templates.create!(
      name: "T",
      mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>Hi {{first_name}}#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"
    )
    @campaign = @team.campaigns.create!(
      email_template: @template,
      sender_address: @sender,
      subject: "Hello {{first_name}}",
      body_mjml: @template.mjml_body,
      status: "draft"
    )
  end

  test "editing a scheduled campaign in the app returns it to draft and says why" do
    @campaign.update_columns(status: "scheduled", scheduled_for: 1.day.from_now)

    patch account_campaign_url(@campaign), params: {campaign: {subject: "A new subject"}}

    assert_redirected_to account_campaign_url(@campaign)
    @campaign.reload
    assert_equal "A new subject", @campaign.subject
    assert_equal "draft", @campaign.status
    follow_redirect!
    assert_match "scheduled again", response.body
  end

  test "a sent campaign's page offers the AI analysis without running it" do
    @campaign.update_columns(status: "sent", sent_at: 1.hour.ago)

    get account_campaign_url(@campaign)

    assert_response :ok
    assert_select "turbo-frame#postmortem:not([src]) a[href=?][data-turbo-prefetch=false]",
      postmortem_account_campaign_path(@campaign)
  end

  test "test_send dispatches one email to current_user in stub mode without changing campaign status" do
    skip "Fixture campaign lacks a valid email_template + sender_address, so CampaignRenderer raises and the controller falls into the alert branch. Re-enable once campaign fixtures are rebuilt."
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    status_before = @campaign.status
    stats_before = @campaign.stats.deep_dup
    begin
      post test_send_account_campaign_url(@campaign)
    ensure
      Rails.application.config.ses_client = original
    end

    assert_redirected_to account_campaign_url(@campaign)
    assert_match(/Test email sent to #{Regexp.escape(@user.email)}/, flash[:notice].to_s)

    @campaign.reload
    assert_equal status_before, @campaign.status
    assert_equal "draft", @campaign.status
    # Stats must NOT be touched by a test send.
    assert_equal stats_before, @campaign.stats
  end

  test "test_send does not modify campaign subject persistently" do
    original_subject = @campaign.subject
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      post test_send_account_campaign_url(@campaign)
    ensure
      Rails.application.config.ses_client = original
    end

    assert_equal original_subject, @campaign.reload.subject
  end

  test "update persists body_markdown through campaign_params" do
    new_markdown = "## My new heading\n\nBody copy with a [link](https://example.com)."

    patch account_campaign_url(@campaign), params: {
      campaign: {body_markdown: new_markdown}
    }

    @campaign.reload
    assert_equal new_markdown, @campaign.body_markdown
    # Legacy body_mjml left untouched — backward compat.
    assert_equal @template.mjml_body, @campaign.body_mjml
  end

  test "update persists plain_text_only through campaign_params" do
    refute @campaign.plain_text_only?

    patch account_campaign_url(@campaign), params: {
      campaign: {plain_text_only: "1", body_markdown: "Just text"}
    }

    assert @campaign.reload.plain_text_only?
  end

  test "Format select sets plain text via delivery_format" do
    refute @campaign.plain_text_only?

    patch account_campaign_url(@campaign), params: {
      campaign: {delivery_format: "plain_text", body_markdown: "Just text"}
    }

    @campaign.reload
    assert @campaign.plain_text_only?
    assert_nil @campaign.email_template_id, "picking plain text must clear the template"
  end

  test "Format select picks a template via delivery_format" do
    other = @team.email_templates.create!(
      name: "T2", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>"
    )

    patch account_campaign_url(@campaign), params: {
      campaign: {delivery_format: other.id.to_s, plain_text_only: nil}
    }

    @campaign.reload
    assert_equal other.id, @campaign.email_template_id
    refute @campaign.plain_text_only?
  end

  test "edit page renders the Format select with a plain-text option and no standalone checkbox" do
    get edit_account_campaign_url(@campaign)
    assert_response :success
    assert_select 'select[name="campaign[delivery_format]"] option[value="plain_text"]', 1
    assert_select 'input[type="checkbox"][name="campaign[plain_text_only]"]', false
  end

  test "a sequence step's email page links to its step in place of Delete" do
    @team.update!(sequences_enabled: true)
    sequence = FactoryBot.create(:sequence, team: @team, name: "Welcome series")
    step = FactoryBot.create(:sequence_step, sequence: sequence)
    campaign = step.reload.campaign
    assert_equal "sequence", campaign.status

    get account_campaign_url(campaign)

    assert_response :success
    assert_select "footer.campaign-show-footer form[action=?]", account_campaign_path(campaign), count: 0
    assert_select "footer.campaign-show-footer a[href=?]", edit_account_sequence_step_path(step),
      text: "Edit or remove this step in Welcome series"
  end

  test "a draft campaign page still offers Delete" do
    get account_campaign_url(@campaign)

    assert_response :success
    assert_select "footer.campaign-show-footer form[action=?]", account_campaign_path(@campaign), count: 1
  end

  test "show disables send when recipient_count is 0" do
    # No subscribers on the team, no segment — recipient_count resolves to 0.
    assert_equal 0, @campaign.recipient_count

    get account_campaign_url(@campaign)

    assert_response :success
    # Disabled-state UI: a disabled button + the zero-recipient amber warning.
    assert_match(/segment matches 0 subscribers|opacity-50 cursor-not-allowed/, response.body)
    # Pivotal: there should NOT be an enabled send_now form when count is 0.
    refute_match(/action="#{Regexp.escape(send_now_account_campaign_path(@campaign))}"/, response.body)
  end

  test "show renders Sent state copy when campaign is sent" do
    recipient = @team.subscribers.create!(email: "sent@example.com", external_id: "sent")
    @campaign.deliveries.create!(subscriber: recipient, status: "sent", ses_message_id: "accepted")
    @campaign.update!(status: "sent", sent_at: Time.utc(2026, 5, 12, 19, 15), stats: {"sent" => 1})
    newcomer = @team.subscribers.create!(email: "later@example.com", external_id: "later")

    get account_campaign_url(@campaign)

    assert_response :success
    assert_select ".campaign-show-hero__subhead", text: "Sent to 1 recipient on May 12, 7:15 PM"

    newcomer.update!(subscribed: false)
    recipient.destroy!
    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: "Sent to 1 recipient on May 12, 7:15 PM"
    # Sent campaigns should NOT show a Send button.
    refute_match(/action="#{Regexp.escape(send_now_account_campaign_path(@campaign))}"/, response.body)
  end

  test "the sent heading distinguishes zero accepted messages from missing stats" do
    %w[failed skipped suppressed].each do |status|
      subscriber = @team.subscribers.create!(email: "#{status}@example.com", external_id: status)
      @campaign.deliveries.create!(subscriber: subscriber, status: status)
    end
    @campaign.update!(status: "sent", sent_at: 1.hour.ago, stats: {"sent" => 0})

    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: /Sent to 0 recipients on/

    @campaign.update!(stats: {})
    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: /\ASent on/
  end

  test "the sent heading omits a count contradicted by accepted deliveries" do
    recipient = @team.subscribers.create!(email: "accepted@example.com", external_id: "accepted")
    @campaign.deliveries.create!(subscriber: recipient, status: "sent", ses_message_id: "accepted")
    @campaign.update!(status: "sent", sent_at: 1.hour.ago, stats: {"sent" => 0})

    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: /\ASent on/
  end

  test "a sent campaign without a timestamp does not fall back to its live audience" do
    @campaign.update!(status: "sent", stats: {"sent" => 2})

    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: "Sent to 2 recipients"
  end

  test "the scheduled heading still counts the current audience" do
    @campaign.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    @team.subscribers.create!(email: "later@example.com", external_id: "later")

    get account_campaign_url(@campaign)
    assert_select ".campaign-show-hero__subhead", text: /Scheduled for .* · 1 recipient ·/
  end

  test "show counts skipped subscribers when the send gap skipped everyone" do
    subscriber = @team.subscribers.create!(email: "recent@example.com", external_id: "recent", subscribed: true)
    @campaign.deliveries.create!(subscriber: subscriber, status: "skipped", error_message: "inside the team's marketing send gap")
    @campaign.update!(status: "sent", sent_at: 1.hour.ago)

    get account_campaign_url(@campaign)

    assert_response :success
    assert_match(/1 skipped, emailed too recently/, response.body)
    refute_match(/No deliveries recorded yet/, response.body)
  end

  test "show explains a broadcast where every recipient was suppressed" do
    subscriber = @team.subscribers.create!(email: "blocked@example.com", external_id: "blocked")
    @campaign.deliveries.create!(subscriber: subscriber, status: "suppressed")
    @campaign.update!(status: "sent", sent_at: 1.hour.ago)

    get account_campaign_url(@campaign)

    assert_response :success
    assert_select ".campaign-show-stats" do
      assert_select ".campaign-show-stats__empty", count: 0
      assert_select ".campaign-show-stats__cell:first-child dd", text: "0"
      assert_select ".campaign-show-stats__sub", text: /1 suppressed/
    end
  end

  test "show keeps suppressed recipients out of attempts and gap skips" do
    %w[sent failed skipped suppressed].each do |status|
      subscriber = @team.subscribers.create!(email: "#{status}@example.com", external_id: status)
      @campaign.deliveries.create!(subscriber: subscriber, status: status, ses_message_id: ("accepted" if status == "sent"))
    end
    @campaign.update!(status: "sent", sent_at: 1.hour.ago)

    get account_campaign_url(@campaign)

    assert_select ".campaign-show-stats__sub", text: "of 2 attempted"
    assert_select ".campaign-show-stats__sub", text: /1 skipped/
    assert_select ".campaign-show-stats__sub", text: /1 suppressed/
  end

  test "show keeps the empty engagement message when there are no deliveries" do
    @campaign.update!(status: "sent", sent_at: 1.hour.ago)

    get account_campaign_url(@campaign)

    assert_select ".campaign-show-stats__empty", text: /No deliveries recorded yet/
  end

  test "the resume callout counts skipped subscribers as handled" do
    fail_partway!

    get account_campaign_url(@campaign)

    assert_match(/sent, failed, suppressed or skipped/, response.body)
  end

  test "send_now is rejected when campaign is not sendable" do
    @campaign.update!(status: "sent", sent_at: 1.hour.ago)

    post send_now_account_campaign_url(@campaign)

    assert_redirected_to account_campaign_url(@campaign)
    assert_match(/Only draft or scheduled/, flash[:alert].to_s)
  end

  # A test send uses an unsaved stand-in subscriber with the author's email.
  # It must leave no subscriber or Delivery behind, or the real send would
  # count the author as already sent and skip their real subscriber row.
  test "a test send doesn't stop the author getting the real send" do
    author = @team.subscribers.create!(email: @user.email, external_id: "author-real", subscribed: true)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      assert_no_difference -> { @team.subscribers.count } do
        post test_send_account_campaign_url(@campaign)
      end
      assert_match(/Test email sent/, flash[:notice].to_s)
      assert_equal 0, @campaign.deliveries.count

      post send_now_account_campaign_url(@campaign)
    ensure
      Rails.application.config.ses_client = original
    end

    assert_equal "sent", @campaign.reload.status
    assert_equal 1, @campaign.deliveries.where(subscriber: author).where.not(ses_message_id: nil).count
  end

  test "test send and preview as explain a suppressed address" do
    Suppression.suppress(team: @team, email: @user.email, reason: "manual")
    subscriber = @team.subscribers.create!(email: "reader@example.com", external_id: "reader", subscribed: true)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      post test_send_account_campaign_url(@campaign)
      assert_equal "Test send failed: #{@user.email} is on this team's suppression list.", flash[:alert]

      post preview_as_account_campaign_url(@campaign), params: {preview_as: subscriber.email}
      assert_equal "Preview send failed: #{@user.email} is on this team's suppression list.", flash[:alert]
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "send now records the confirmed audience the job re-checks" do
    segment = @team.segments.create!(name: "Some", definition: {"predicate" => "external_id = 'x'"})
    segmented = @team.campaigns.create!(subject: "Seg", plain_text_only: true, body_markdown: "Hi#{EMAIL_FOOTER}", status: "draft", segment: segment, all_subscribers_confirmed: true)
    @campaign.update_columns(all_subscribers_confirmed: false)
    segmented.update!(sender_address: @sender)
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      post send_now_account_campaign_url(@campaign)
      post send_now_account_campaign_url(segmented)
    ensure
      Rails.application.config.ses_client = original
    end

    assert @campaign.reload.all_subscribers_confirmed?
    assert_equal "sent", @campaign.status
    refute segmented.reload.all_subscribers_confirmed?
  end

  test "show explains why a scheduled campaign went back to draft" do
    @campaign.update_columns(unscheduled_reason: ScheduledCampaignDispatchJob::UNCONFIRMED_REASON)

    get account_campaign_url(@campaign)

    assert_response :success
    assert_match(/<strong>Not sent./, response.body)
    assert_match(/without a segment/, response.body)
  end

  def fail_partway!
    a = @team.subscribers.create!(email: "a@example.com", external_id: "resume-a", subscribed: true)
    @team.subscribers.create!(email: "b@example.com", external_id: "resume-b", subscribed: true)
    @campaign.update!(status: "sending")
    @campaign.deliveries.create!(subscriber: a, status: "sent", ses_message_id: "first-run", sent_at: 1.hour.ago)
    @campaign.update!(status: "failed")
    a
  end

  test "show offers to resume a failed send to the remaining subscribers" do
    fail_partway!

    get account_campaign_url(@campaign)

    assert_response :success
    assert_match(/action="#{Regexp.escape(resume_send_account_campaign_path(@campaign))}"/, response.body)
    assert_match(/Resume send to 1 remaining/, response.body)
    assert_match(/stopped before it finished/, response.body)
  end

  test "show does not offer resume while a send is still making progress" do
    @campaign.update!(status: "sending")

    get account_campaign_url(@campaign)

    assert_response :success
    refute_match(/resume_send/, response.body)
  end

  test "resume_send mails only subscribers who haven't received the campaign" do
    a = fail_partway!
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      post resume_send_account_campaign_url(@campaign)
    ensure
      Rails.application.config.ses_client = original
    end

    assert_redirected_to account_campaign_url(@campaign)
    assert_equal "sent", @campaign.reload.status
    assert_equal 2, @campaign.deliveries.count
    assert_equal ["first-run"], @campaign.deliveries.where(subscriber: a).pluck(:ses_message_id)
  end

  test "resume_send is rejected for a campaign that isn't failed or stuck" do
    post resume_send_account_campaign_url(@campaign)

    assert_redirected_to account_campaign_url(@campaign)
    assert_match(/can be resumed/, flash[:alert].to_s)
    assert_equal "draft", @campaign.reload.status
  end

  # The campaign edit form's Audience + Settings sections rely on visible
  # native <select> dropdowns for segment, sender, and template. The
  # upstream super_select / select2 chain wasn't surfacing a visible widget
  # on this page (2026-05-12), so we render plain selects directly.
  # If this regresses, the dropdowns disappear and the campaign becomes
  # unauthorable — pin the markup.
  test "edit page renders visible select dropdowns for segment, sender, and template" do
    # Need a segment for segment_id options to exist; the others are pre-seeded
    # in setup (sender_address, email_template).
    @team.segments.create!(name: "Subscribed only", predicate: {})

    get edit_account_campaign_url(@campaign)
    assert_response :success

    # Native <select> elements with the matching name attribute MUST be present.
    assert_select 'select[name="campaign[segment_id]"]', 1
    assert_select 'select[name="campaign[sender_address_id]"]', 1
    # The template choice is now folded into the single "Format" select.
    assert_select 'select[name="campaign[delivery_format]"]', 1

    # And only one "(optional)" suffix per label — no double-marker bug.
    refute_match(/Segment\s*\(optional\).*\(optional\)/m, response.body)
  end

  test "the form says that a date alone doesn't schedule the campaign" do
    get edit_account_campaign_url(@campaign)
    hint = css_select("#campaign_scheduled_for + p").text.squish
    assert_equal "Saving a date doesn't schedule the campaign yet. Send always sends right away. Times are in UTC.", hint

    # The agent can schedule one. Then the date in the form does count.
    @campaign.update!(status: "scheduled", scheduled_for: 1.day.from_now)
    get edit_account_campaign_url(@campaign)
    assert_equal "Send always sends right away. Times are in UTC.", css_select("#campaign_scheduled_for + p").text.squish
  end

  test "Send's confirmation says that a draft's future date is ignored" do
    @team.subscribers.create!(email: "reader@example.com", external_id: "reader", subscribed: true)
    confirmation = -> {
      get account_campaign_url(@campaign)
      css_select("form[action='#{send_now_account_campaign_path(@campaign)}'] button").first["data-turbo-confirm"]
    }
    plain = "About to send to 1 subscriber. Cannot be undone. Continue?"
    assert_equal plain, confirmation.call

    @campaign.update!(scheduled_for: 1.day.from_now)
    assert_equal "About to send to 1 subscriber. The date you set is ignored. Cannot be undone. Continue?", confirmation.call

    @campaign.update!(scheduled_for: 1.day.ago)
    assert_equal plain, confirmation.call
  end

  # Regression for B6 (deep QA 2026-05-13): the "Scheduled For" label rendered
  # with no input below it because the ejected `_field.html.erb` lost the
  # content_for handoff from the gem's date_and_time_field partial. Pin a
  # plain native datetime-local input so users can actually schedule.
  test "edit page renders a visible scheduled_for input" do
    get edit_account_campaign_url(@campaign)
    assert_response :success
    assert_select 'input[type="datetime-local"][name="campaign[scheduled_for]"]', 1
  end

  test "preview_frame accepts POST with in-memory body and renders without saving" do
    @template.update!(
      mjml_body: <<~MJML
        <mjml>
          <mj-body>
            <mj-section><mj-column><mj-text>TEMPLATE CHROME</mj-text></mj-column></mj-section>
            {{body}}
          </mj-body>
        </mjml>
      MJML
    )
    original_body = "## Original\n\nThis is what's persisted."
    @campaign.update!(body_markdown: original_body, body_mjml: nil)

    overridden_body = "## Live edit\n\nThis only exists in the editor."

    post preview_frame_account_campaign_url(@campaign),
      params: {body_markdown: overridden_body, subject: "Live subject", preheader: "Live preheader"},
      as: :json

    assert_response :success
    # The render uses the override, not the persisted body.
    assert_match(/Live edit/, response.body)
    refute_match(/Original/, response.body)
    # And the campaign is NOT persisted — verify by reload.
    @campaign.reload
    assert_equal original_body, @campaign.body_markdown
  end

  test "preview_frame opened on its own is sandboxed without scripts" do
    # `| raw` opts out of escaping, so live markup reaches the frame and the CSP is what contains it.
    @campaign.update!(body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>{{ name | raw }}</mj-text></mj-column></mj-section></mj-body></mjml>")
    @team.subscribers.create!(external_id: "u1", email: "a@example.com", name: "<img/src='x'onerror='alert(1)'>", subscribed: true)

    get preview_frame_account_campaign_url(@campaign)

    assert_response :success
    assert_match(/<img[^>]* onerror="alert\(1\)"/, response.body)
    assert_equal "sandbox allow-same-origin; frame-ancestors 'self'", response.headers["Content-Security-Policy"]
  end

  test "preview_frame POST refuses another team's template as the delivery format" do
    other_template = create(:team).email_templates.create!(
      name: "Other",
      mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>OTHER TEAM TEMPLATE</mj-text></mj-column></mj-section>{{body}}</mj-body></mjml>"
    )
    @campaign.update!(body_markdown: "Hello", body_mjml: nil)

    post preview_frame_account_campaign_url(@campaign),
      params: {delivery_format: other_template.id.to_s}, as: :json

    assert_response :not_found
    refute_includes response.body, "OTHER TEAM TEMPLATE"
    assert_equal @template.id, @campaign.reload.email_template_id
  end

  test "top links link a clicked web page but not a clicked javascript: URL" do
    subscriber = @team.subscribers.create!(external_id: "u1", email: "a@example.com", subscribed: true)
    @campaign.update_columns(status: "sent", sent_at: 1.hour.ago)
    delivery = @campaign.deliveries.create!(subscriber: subscriber, sent_at: 1.hour.ago, status: "sent")
    ["https://example.com/a", "javascript:alert(1)"].each do |url|
      delivery.click_events.create!(clicked_at: 1.minute.ago, url: url)
    end

    get account_campaign_url(@campaign)

    assert_select ".campaign-show-links__url", count: 2
    assert_select ".campaign-show-links__url a", count: 1
    assert_select ".campaign-show-links__url a[href=?]", "https://example.com/a"
    assert_select ".campaign-show-links__url", text: "javascript:alert(1)"
  end

  test "update attaches an image asset to the campaign" do
    file = fixture_file_upload("test-logo.png", "image/png")

    assert_difference -> { @campaign.assets.count }, 1 do
      patch account_campaign_url(@campaign), params: {
        campaign: {assets: [file]}
      }
    end

    assert_redirected_to account_campaign_url(@campaign)
    @campaign.reload
    assert_predicate @campaign.assets, :attached?
  end

  # upload_asset now creates a standalone EmailImage (blob in the dedicated
  # email_media storage service) instead of attaching to the campaign's
  # `assets` collection — so the embedded URL outlives the campaign. The
  # JSON contract (`url`, `name`, `asset_id`) is unchanged for the markdown
  # editor JS.
  test "upload_asset creates an EmailImage and returns a permanent URL" do
    file = fixture_file_upload("test-logo.png", "image/png")

    assert_difference -> { EmailImage.count }, 1 do
      assert_no_difference -> { @campaign.assets.count } do
        post upload_asset_account_campaign_url(@campaign), params: {file: file}
      end
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert body["url"].present?, "expected JSON to include a url"
    assert_equal "test-logo.png", body["name"]
    assert body["asset_id"].present?

    email_image = EmailImage.last
    assert_equal @team, email_image.team
    assert_equal body["asset_id"], email_image.id
    assert_predicate email_image.file, :attached?
  end

  test "upload_asset rejects a non-image file" do
    file = fixture_file_upload("not-an-image.txt", "text/plain")

    assert_no_difference -> { EmailImage.count } do
      post upload_asset_account_campaign_url(@campaign), params: {file: file}
    end

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_match(/image/i, body["error"])
  end

  test "upload_asset returns 422 when no file is provided" do
    post upload_asset_account_campaign_url(@campaign), params: {}

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_match(/No file/i, body["error"])
  end

  test "destroy explains why a sequence campaign is kept" do
    step = FactoryBot.create(:sequence, team: @team).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step")
    campaign = step.campaign

    assert_no_difference "Campaign.count" do
      delete account_campaign_path(campaign)
    end
    assert_redirected_to account_campaign_path(campaign)
    assert_match(/Remove the step instead/, flash[:alert])
    assert_nil flash[:notice]

    delete account_campaign_path(campaign), as: :json
    assert_response :unprocessable_entity
    assert_match(/Remove the step instead/, response.parsed_body.fetch("base").first)
    assert_equal campaign.id, step.reload.campaign_id
  end

  test "destroy redirects to the campaign list for a draft" do
    assert_difference "Campaign.count", -1 do
      delete account_campaign_path(@campaign)
    end
    assert_redirected_to account_team_campaigns_path(@team)
    assert_equal I18n.t("campaigns.notifications.destroyed"), flash[:notice]
  end

  test "destroy_asset purges the campaign attachment" do
    @campaign.assets.attach(
      io: File.open(Rails.root.join("test/fixtures/files/test-logo.png")),
      filename: "test-logo.png",
      content_type: "image/png"
    )
    attachment = @campaign.assets.attachments.first

    delete asset_account_campaign_url(@campaign, asset_id: attachment.id)

    assert_redirected_to edit_account_campaign_url(@campaign)
    @campaign.reload
    refute_predicate @campaign.assets, :attached?
  end

  test "preview_frame renders the campaign HTML inline" do
    @template.update!(
      mjml_body: <<~MJML
        <mjml>
          <mj-body>
            <mj-section><mj-column><mj-text>TEMPLATE CHROME</mj-text></mj-column></mj-section>
            {{body}}
          </mj-body>
        </mjml>
      MJML
    )
    @campaign.update!(
      body_markdown: "## Preview Heading\n\nPreview body.",
      body_mjml: nil
    )

    get preview_frame_account_campaign_url(@campaign)

    assert_response :success
    assert_match(/Preview Heading/, response.body)
    assert_match(/TEMPLATE CHROME/, response.body)
  end

  test "preview_as finds a subscriber whatever the capitals, including legacy rows" do
    lower = @team.subscribers.create!(email: "lower@acme.example", external_id: "lower")
    legacy = create_legacy_subscriber(@team, "Legacy@Acme.example", external_id: "legacy")
    create_legacy_subscriber(create(:team), "Other@Acme.example", external_id: "other")
    @campaign.update!(subject: "Hi {{external_id}}", email_template: nil, plain_text_only: true,
      body_markdown: "Hello {{unsubscribe_url}}", body_mjml: nil)

    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    client.stub_responses(:send_email, message_id: "stub-preview-case")
    original = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team, **| client }
    begin
      {"LOWER@acme.example" => lower, "legacy@acme.example" => legacy, "Legacy@Acme.example" => legacy}.each do |typed, expected|
        post preview_as_account_campaign_url(@campaign), params: {preview_as: typed}
        assert_redirected_to account_campaign_url(@campaign)
        assert_match "sent to your inbox", flash[:notice], typed
        subject = client.api_requests.rfind { |r| r[:operation_name] == :send_email }.dig(:params, :content, :simple, :subject, :data)
        assert_equal "[PREVIEW AS #{expected.email}] Hi #{expected.external_id}", subject, typed
      end

      post preview_as_account_campaign_url(@campaign), params: {preview_as: "other@acme.example"}
      assert_match(/No subscriber/i, flash[:alert].to_s)
    ensure
      Ses::ClientFor.define_singleton_method(:call, original)
    end
  end

  test "preview_as renders the selected subscriber and delivers only to the author" do
    company = @team.companies.create!(
      name: "Acme Corp",
      external_id: "co-acme",
      custom_attributes: {"plan" => "enterprise"}
    )
    subscriber = @team.subscribers.create!(
      email: "alice@acme.example",
      external_id: "source-alice",
      name: "Alice Smith",
      company: company,
      custom_attributes: {"region" => "west"}
    )
    Suppression.suppress(team: @team, email: subscriber.email, reason: "manual")
    @campaign.update!(
      subject: "Hello {{first_name}} ({{external_id}})",
      email_template: nil,
      plain_text_only: true,
      body_markdown: "Email={{email}} ID={{external_id}} Company={{company.name}} " \
        "Plan={{company.custom_data.plan}} Region={{custom_data.region}} {{unsubscribe_url}}",
      body_mjml: nil
    )

    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    client.stub_responses(:send_email, message_id: "stub-preview-1")
    original = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team, **| client }

    begin
      assert_no_difference %w[Subscriber.count Delivery.count] do
        assert_no_changes -> { subscriber.reload.attributes } do
          post preview_as_account_campaign_url(@campaign), params: {preview_as: subscriber.email}
        end
      end
    ensure
      Ses::ClientFor.define_singleton_method(:call, original)
    end

    assert_redirected_to account_campaign_url(@campaign)
    assert_match "sent to your inbox", flash[:notice]
    sends = client.api_requests.select { |request| request[:operation_name] == :send_email }
    assert_equal 1, sends.size
    params = sends.first.fetch(:params)
    assert_equal({to_addresses: [@user.email]}, params.fetch(:destination))
    content = params.dig(:content, :simple)
    expected_subject = "[PREVIEW AS #{subscriber.email}] Hello Alice (source-alice)"
    expected_body = "Email=#{subscriber.email} ID=source-alice Company=Acme Corp " \
      "Plan=enterprise Region=west https://#{UnsubscribeUrlHelper.host_for(team: @team)}/unsubscribe/preview-only"
    assert_equal [expected_subject, expected_body],
      [content.dig(:subject, :data), content.dig(:body, :text, :data)]
    assert_equal "Hello {{first_name}} ({{external_id}})", @campaign.reload.subject
  end
end
