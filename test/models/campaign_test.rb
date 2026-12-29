require "test_helper"

class CampaignTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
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
      subject: "Hello",
      body_mjml: @template.mjml_body,
      status: "draft"
    )
  end

  test "sendable? is true for draft and scheduled, false otherwise" do
    @campaign.status = "draft"
    assert @campaign.sendable?

    @campaign.status = "scheduled"
    assert @campaign.sendable?

    %w[sending sent failed].each do |s|
      @campaign.status = s
      refute @campaign.sendable?, "expected sendable? to be false for #{s}"
    end
  end

  test "send_now transitions to sent and sets sent_at" do
    @team.subscribers.create!(email: "ann@example.com", external_id: "campaign-test-a", subscribed: true)
    @campaign.update!(all_subscribers_confirmed: true)

    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      SendCampaignJob.perform_now(@campaign.id)
    ensure
      Rails.application.config.ses_client = original
    end

    @campaign.reload
    assert_equal "sent", @campaign.status
    assert_not_nil @campaign.sent_at, "expected sent_at to be populated after a successful send"
    assert_in_delta Time.current, @campaign.sent_at, 5.seconds
  end

  test "status validation rejects values outside STATUSES" do
    @campaign.status = "draftish"
    refute @campaign.valid?
    assert @campaign.errors[:status].any?
  end

  test "STATUSES constant covers the documented state machine values" do
    assert_equal %w[draft scheduled sending sent failed sequence], Campaign::STATUSES
  end

  test "accepts an attached image asset" do
    @campaign.assets.attach(
      io: File.open(Rails.root.join("test/fixtures/files/test-logo.png")),
      filename: "test-logo.png",
      content_type: "image/png"
    )

    assert @campaign.valid?, @campaign.errors.full_messages.to_sentence
    assert_predicate @campaign.assets, :attached?
    assert_equal 1, @campaign.assets.count
  end

  test "rejects a non-image asset" do
    @campaign.assets.attach(
      io: File.open(Rails.root.join("test/fixtures/files/not-an-image.txt")),
      filename: "not-an-image.txt",
      content_type: "text/plain"
    )

    refute @campaign.valid?
    assert(@campaign.errors[:assets].any? { |m| m =~ /image/i },
      "expected an :assets error mentioning 'image', got #{@campaign.errors[:assets].inspect}")
  end

  test "rejects an asset that exceeds the size limit" do
    @campaign.assets.attach(
      io: File.open(Rails.root.join("test/fixtures/files/test-logo.png")),
      filename: "huge.png",
      content_type: "image/png"
    )
    blob = @campaign.assets.last.blob
    blob.update_column(:byte_size, Campaign::ASSET_MAX_BYTES + 1)

    refute @campaign.valid?
    assert(@campaign.errors[:assets].any? { |m| m =~ /smaller|MB|size/i },
      "expected a size error, got #{@campaign.errors[:assets].inspect}")
  end

  test "delivery_stats returns zero counts when there are no deliveries" do
    stats = @campaign.delivery_stats
    %i[sent delivered opened opened_automated opened_raw clicked clicks_total clicked_automated
      clicked_raw clicks_total_raw bounced complained unsubscribed failed skipped suppressed].each do |k|
      assert_equal 0, stats[k], "expected #{k} = 0"
    end
  end

  test "delivery_stats aggregates across the delivery scopes" do
    subs = 6.times.map do |i|
      @team.subscribers.create!(email: "ds#{i}@example.com", external_id: "ds-#{i}", subscribed: true)
    end

    # Plain sent (delivered to MTA, opened, clicked twice by a person).
    clicker = Delivery.create!(
      campaign: @campaign, subscriber: subs[0],
      ses_message_id: "ds-1", sent_at: 1.hour.ago,
      delivered_at: 50.minutes.ago, opened_at: 40.minutes.ago,
      clicked_at: 30.minutes.ago, click_count: 2
    )
    clicker.open_events.create!(opened_at: 40.minutes.ago, user_agent: "Mozilla/5.0 (Macintosh) Firefox/130")
    clicker.click_events.create!(url: "https://example.com/a", clicked_at: 30.minutes.ago, user_agent: "Firefox")
    clicker.click_events.create!(url: "https://example.com/b", clicked_at: 29.minutes.ago, user_agent: "Firefox")
    # Sent + delivered only.
    Delivery.create!(
      campaign: @campaign, subscriber: subs[1],
      ses_message_id: "ds-2", sent_at: 1.hour.ago,
      delivered_at: 50.minutes.ago, status: "delivered"
    )
    # Bounced (has ses_message_id, so still counts as sent).
    Delivery.create!(
      campaign: @campaign, subscriber: subs[2],
      ses_message_id: "ds-3", sent_at: 1.hour.ago,
      bounced_at: 20.minutes.ago, status: "bounced"
    )
    # Complained.
    Delivery.create!(
      campaign: @campaign, subscriber: subs[3],
      ses_message_id: "ds-4", sent_at: 1.hour.ago,
      complained_at: 10.minutes.ago, status: "complained"
    )
    # Unsubscribed via in-email link.
    Delivery.create!(
      campaign: @campaign, subscriber: subs[4],
      ses_message_id: "ds-5", sent_at: 1.hour.ago,
      delivered_at: 50.minutes.ago, unsubscribed_at: 5.minutes.ago
    )
    # Failed (no message id).
    Delivery.create!(
      campaign: @campaign, subscriber: subs[5],
      status: "failed", error_message: "boom"
    )

    stats = @campaign.delivery_stats
    assert_equal 5, stats[:sent]         # rows with ses_message_id
    assert_equal 3, stats[:delivered]    # rows with delivered_at
    assert_equal 1, stats[:opened]
    assert_equal 1, stats[:clicked]
    assert_equal 2, stats[:clicks_total]
    assert_equal 1, stats[:bounced]
    assert_equal 1, stats[:complained]
    assert_equal 1, stats[:unsubscribed]
    assert_equal 1, stats[:failed]
  end

  test "delivery_stats counts suppressed recipients apart from sent and failed" do
    sent_to = @team.subscribers.create!(email: "ok@example.com", external_id: "ok", subscribed: true)
    blocked = @team.subscribers.create!(email: "blocked@example.com", external_id: "blocked", subscribed: true)
    Delivery.create!(campaign: @campaign, subscriber: sent_to, ses_message_id: "sup-1", sent_at: 1.hour.ago)
    Delivery.create!(campaign: @campaign, subscriber: blocked, status: "suppressed")

    stats = @campaign.delivery_stats
    assert_equal 1, stats[:suppressed]
    assert_equal 1, stats[:sent]
    assert_equal 0, stats[:failed]
    assert_equal 0, stats[:skipped]
  end

  test "delivery_stats reports human clicks/opens as the headline and machine traffic alongside" do
    subs = 4.times.map do |i|
      @team.subscribers.create!(email: "hm#{i}@example.com", external_id: "hm-#{i}", subscribed: true)
    end
    delivered = 2.hours.ago

    # Scanner only: every link hit seconds after delivery, raw columns set.
    scanned = Delivery.create!(campaign: @campaign, subscriber: subs[0], ses_message_id: "hm-1",
      sent_at: delivered, delivered_at: delivered, opened_at: delivered + 5.seconds,
      clicked_at: delivered + 10.seconds, click_count: 3, last_clicked_url: "https://example.com/c")
    scanned.open_events.create!(opened_at: delivered + 5.seconds, automated: true, automated_reason: "apple_mpp")
    %w[a b c].each_with_index do |path, i|
      scanned.click_events.create!(url: "https://example.com/#{path}", clicked_at: delivered + (10 + i).seconds,
        automated: true, automated_reason: "too_fast")
    end

    # Scanner pass, then the real reader an hour later on one link.
    mixed = Delivery.create!(campaign: @campaign, subscriber: subs[1], ses_message_id: "hm-2",
      sent_at: delivered, delivered_at: delivered, opened_at: delivered + 5.seconds,
      clicked_at: delivered + 10.seconds, click_count: 3, last_clicked_url: "https://example.com/a")
    mixed.open_events.create!(opened_at: delivered + 5.seconds, automated: true, automated_reason: "too_fast")
    mixed.click_events.create!(url: "https://example.com/a", clicked_at: delivered + 10.seconds,
      automated: true, automated_reason: "too_fast")
    mixed.click_events.create!(url: "https://example.com/b", clicked_at: delivered + 11.seconds,
      automated: true, automated_reason: "too_fast")
    mixed.click_events.create!(url: "https://example.com/a", clicked_at: delivered + 1.hour, user_agent: "Safari")

    # Apple MPP open only — no human signal at all.
    mpp = Delivery.create!(campaign: @campaign, subscriber: subs[2], ses_message_id: "hm-3",
      sent_at: delivered, delivered_at: delivered, opened_at: delivered + 3.seconds)
    mpp.open_events.create!(opened_at: delivered + 3.seconds, automated: true, automated_reason: "apple_mpp")

    # A real open, no click.
    reader = Delivery.create!(campaign: @campaign, subscriber: subs[3], ses_message_id: "hm-4",
      sent_at: delivered, delivered_at: delivered, opened_at: delivered + 30.minutes)
    reader.open_events.create!(opened_at: delivered + 30.minutes, user_agent: "Mozilla/5.0 (Windows NT 10.0) Thunderbird/128")

    stats = @campaign.delivery_stats
    assert_equal 1, stats[:clicked], "only the mixed recipient clicked as a person"
    assert_equal 1, stats[:clicks_total]
    assert_equal 1, stats[:clicked_automated], "scanner-only recipient"
    assert_equal 2, stats[:clicked_raw]
    assert_equal 6, stats[:clicks_total_raw]
    # Human opens: the real reader + the mixed recipient (a human click
    # implies an open even though their pixel fetch was a scanner).
    assert_equal 2, stats[:opened]
    assert_equal 2, stats[:opened_automated], "scanned + mpp"
    assert_equal 4, stats[:opened_raw]
  end

  test "top_links returns [] when no recipient has clicked a tracked URL" do
    @team.subscribers.create!(email: "noclick@example.com", external_id: "tl-noclick", subscribed: true)
    assert_equal [], @campaign.top_links
  end

  test "top_links counts human unique/total per URL from click events, crediting every link clicked" do
    subs = 3.times.map do |i|
      @team.subscribers.create!(email: "tl#{i}@example.com", external_id: "tl-#{i}", subscribed: true)
    end
    deliveries = subs.each_with_index.map do |sub, i|
      Delivery.create!(campaign: @campaign, subscriber: sub, ses_message_id: "tl-#{i}",
        sent_at: 2.hours.ago, delivered_at: 2.hours.ago)
    end
    foo = "https://foo.example.com/landing"
    bar = "https://bar.example.com/x"

    # Recipient 0 clicks foo twice and bar once — both links get credit.
    deliveries[0].click_events.create!(url: foo, clicked_at: 1.hour.ago, user_agent: "Firefox")
    deliveries[0].click_events.create!(url: foo, clicked_at: 50.minutes.ago, user_agent: "Firefox")
    deliveries[0].click_events.create!(url: bar, clicked_at: 40.minutes.ago, user_agent: "Firefox")
    # Recipient 1 clicks foo once.
    deliveries[1].click_events.create!(url: foo, clicked_at: 30.minutes.ago, user_agent: "Safari")
    # Recipient 2 is a scanner on both links.
    deliveries[2].click_events.create!(url: foo, clicked_at: 2.hours.ago, automated: true, automated_reason: "too_fast")
    deliveries[2].click_events.create!(url: bar, clicked_at: 2.hours.ago, automated: true, automated_reason: "too_fast")
    # Honeypot hits never show up as a link.
    deliveries[2].click_events.create!(clicked_at: 2.hours.ago, honeypot: true, automated: true, automated_reason: "honeypot")

    rows = @campaign.top_links

    assert_equal 2, rows.size
    assert_equal({url: foo, unique_clicks: 2, total_clicks: 3, automated_clicks: 1}, rows[0])
    assert_equal({url: bar, unique_clicks: 1, total_clicks: 1, automated_clicks: 1}, rows[1])
  end

  test "top_links lists scanner-only links below human-clicked ones" do
    sub = @team.subscribers.create!(email: "so@example.com", external_id: "so", subscribed: true)
    d = Delivery.create!(campaign: @campaign, subscriber: sub, ses_message_id: "so-1",
      sent_at: 2.hours.ago, delivered_at: 2.hours.ago)
    d.click_events.create!(url: "https://example.com/scanned", clicked_at: 2.hours.ago,
      automated: true, automated_reason: "scanner_user_agent")
    d.click_events.create!(url: "https://example.com/human", clicked_at: 1.hour.ago, user_agent: "Firefox")

    rows = @campaign.top_links
    assert_equal %w[https://example.com/human https://example.com/scanned], rows.map { |r| r[:url] }
    assert_equal 0, rows[1][:total_clicks]
    assert_equal 1, rows[1][:automated_clicks]
  end

  test "top_links honours the limit argument" do
    sub = @team.subscribers.create!(email: "lim@example.com", external_id: "lim", subscribed: true)
    d = Delivery.create!(campaign: @campaign, subscriber: sub, ses_message_id: "lim-1",
      sent_at: 2.hours.ago, delivered_at: 2.hours.ago)
    5.times do |i|
      (5 - i).times do |n|
        d.click_events.create!(url: "https://example.com/link-#{i}", clicked_at: (60 - n).minutes.ago, user_agent: "Firefox")
      end
    end

    rows = @campaign.top_links(limit: 3)
    assert_equal %w[https://example.com/link-0 https://example.com/link-1 https://example.com/link-2], rows.map { |r| r[:url] }
  end

  # ---------------------------------------------------------------------
  # PaperTrail audit-history wiring. These tests guard:
  #   1. Versions are created on create / update / destroy.
  #   2. The diff (object_changes) captures the actual edit so the
  #      History UI can render it.
  #   3. The `updated_at` ignore filter actually filters — a `touch` that
  #      only bumps updated_at must NOT create a version.
  # ---------------------------------------------------------------------
  test "paper_trail records a version on create" do
    assert_equal 1, @campaign.versions.count, "expected one :create version after setup"
    assert_equal "create", @campaign.versions.last.event
  end

  test "paper_trail records a version on update with the diff in object_changes" do
    assert_difference -> { @campaign.versions.count }, 1 do
      @campaign.update!(subject: "New subject")
    end
    v = @campaign.versions.last
    assert_equal "update", v.event
    changes = parse_paper_trail_changes(v.object_changes)
    assert_includes changes.keys, "subject"
    assert_equal ["Hello", "New subject"], changes["subject"]
  end

  test "paper_trail ignores updated_at-only saves" do
    # `touch` bumps only updated_at — that column is in `ignore:`, so no
    # version should land.
    assert_no_difference -> { @campaign.versions.count } do
      @campaign.touch
    end
  end

  # ---------------------------------------------------------------------
  # Plain-text-only campaigns
  # ---------------------------------------------------------------------
  test "plain_text_only campaign is valid with a markdown body and no template" do
    campaign = @team.campaigns.new(
      sender_address: @sender,
      subject: "Plain",
      plain_text_only: true,
      body_markdown: "Just text",
      status: "draft"
    )
    assert campaign.valid?, campaign.errors.full_messages.to_sentence
  end

  test "plain_text_only campaign requires a plain-text (markdown) body" do
    # body_mjml satisfies the generic body-presence check, so this isolates the
    # plain-text-specific rule: a plain-text campaign needs its own text body.
    campaign = @team.campaigns.new(
      email_template: @template,
      sender_address: @sender,
      subject: "Plain",
      body_mjml: @template.mjml_body,
      plain_text_only: true,
      body_markdown: ""
    )
    refute campaign.valid?
    assert(campaign.errors[:base].any? { |m| m =~ /plain.?text/i },
      "expected a base error about the missing plain-text body, got #{campaign.errors[:base].inspect}")
  end

  test "preview_html for a plain-text campaign returns escaped text, not MJML chrome" do
    @team.subscribers.create!(
      email: "pv@example.com", external_id: "pv", subscribed: true, name: "Pat Lee"
    )
    @campaign.update!(
      plain_text_only: true,
      body_markdown: "Hello {{first_name}}\n\nLine two",
      body_mjml: nil,
      email_template: nil
    )

    html = @campaign.preview_html

    assert_includes html, "Hello Pat"
    assert_includes html, "<pre"
    refute_includes html, "mj-", "preview must not render MJML for a plain-text campaign"
  end

  # ---------------------------------------------------------------------
  # delivery_format — the single "Format" control that unifies the template
  # choice and the plain-text option (no separate checkbox).
  # ---------------------------------------------------------------------
  test "delivery_format reports plain_text when plain_text_only" do
    @campaign.plain_text_only = true
    assert_equal "plain_text", @campaign.delivery_format
  end

  test "another team's template gives the same errors whatever it holds" do
    other = create(:team)
    full = other.email_templates.create!(name: "Full", mjml_body: "<mjml><mj-body></mj-body></mjml>")
    empty = other.email_templates.create!(name: "Empty", mjml_body: "")
    missing_id = EmailTemplate.maximum(:id) + 1000

    messages = [full.id, empty.id, missing_id].map do |template_id|
      campaign = @team.campaigns.new(subject: "Hi", email_template_id: template_id, status: "draft")
      assert_not campaign.valid?
      campaign.errors.full_messages.sort
    end

    assert_equal messages[0], messages[1]
    assert_equal messages[0], messages[2]
  end

  test "a campaign with no body of its own is valid with the team's own template" do
    campaign = @team.campaigns.new(subject: "Hi", email_template: @template, status: "draft")
    assert campaign.valid?, campaign.errors.full_messages.to_sentence
  end

  test "delivery_format reports the selected template id" do
    assert_equal @template.id.to_s, @campaign.delivery_format
  end

  test "delivery_format is blank when there is no template and not plain text" do
    @campaign.email_template = nil
    @campaign.plain_text_only = false
    assert_equal "", @campaign.delivery_format
  end

  test "setting delivery_format to plain_text enables plain text and clears the template" do
    @campaign.delivery_format = "plain_text"
    assert @campaign.plain_text_only?
    assert_nil @campaign.email_template_id
  end

  test "setting delivery_format to a template id selects it and disables plain text" do
    @campaign.update!(plain_text_only: true, body_markdown: "x")
    @campaign.delivery_format = @template.id.to_s
    assert_equal @template.id, @campaign.email_template_id
    refute @campaign.plain_text_only?
  end

  test "a plain-text campaign cannot also keep a template (single-axis invariant)" do
    @campaign.update!(email_template: @template, plain_text_only: true, body_markdown: "x")
    @campaign.reload
    assert @campaign.plain_text_only?
    assert_nil @campaign.email_template_id,
      "plain_text_only must clear email_template_id on save, even when set directly (MCP/API path)"
  end

  test "paper_trail records a version on destroy" do
    id = @campaign.id
    @campaign.destroy!
    destroy_version = PaperTrail::Version
      .where(item_type: "Campaign", item_id: id, event: "destroy")
      .last
    assert_not_nil destroy_version, "expected a :destroy version row to be persisted"
  end

  test "a campaign cannot use another team's sender address" do
    other_sender = create(:team).sender_addresses.create!(
      email: "ceo@other.example", name: "Other", verified: true, ses_status: "verified"
    )
    @campaign.sender_address_id = other_sender.id

    refute @campaign.valid?
    assert @campaign.errors.added?(:sender_address_id, :invalid)
  end

  test "a campaign can use its own team's sender address before it is verified" do
    @campaign.sender_address = @team.sender_addresses.create!(email: "new@example.com", name: "New")

    assert @campaign.valid?, @campaign.errors.full_messages.to_sentence
  end

  test "a step's backing campaign only takes the step's content" do
    team = create(:team)
    template = team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    sender = team.sender_addresses.create!(email: "other@example.com", verified: true, ses_status: "verified")
    segment = team.segments.create!(name: "S", definition: {"predicate" => "subscribed = 1"})
    step = create(:sequence, team: team).steps.create!(delay_minutes: 0, subject: "Welcome", preheader: "Hi", body_markdown: "Step copy", email_template: template)

    {
      subject: "Changed", preheader: "Changed", body_markdown: "Changed", body_mjml: template.mjml_body,
      email_template_id: nil, plain_text_only: true, segment_id: segment.id, sender_address_id: sender.id
    }.each do |name, value|
      campaign = Campaign.find(step.campaign_id)

      refute campaign.update(name => value), name
      assert_includes campaign.errors[:base], "This email belongs to a sequence step. Edit the step instead."
      assert_equal [step.campaign_content[name]], [campaign.reload[name]], name
    end

    assert Campaign.find(step.campaign_id).update(subject: "Welcome", scheduled_for: 1.day.from_now)
  end

  test "edits to the step and the sequence still reach the backing campaign" do
    team = create(:team)
    template = team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body>{{body}}</mj-body></mjml>")
    sender = team.sender_addresses.create!(email: "new@example.com", verified: true, ses_status: "verified")
    sequence = create(:sequence, team: team)
    step = sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step copy")

    step.update!(subject: "Welcome 2", preheader: "Pre", body_markdown: "New copy", email_template: template)
    assert_equal ["Welcome 2", "Pre", "New copy", template.id, false],
      Campaign.find(step.campaign_id).values_at(:subject, :preheader, :body_markdown, :email_template_id, :plain_text_only)

    step.update!(email_template: nil)
    assert Campaign.find(step.campaign_id).plain_text_only?

    Sequence.find(sequence.id).update!(sender_address: sender)
    assert_equal sender.id, Campaign.find(step.campaign_id).sender_address_id
  end

  test "a sequence can change sender while a backing campaign still differs from its step" do
    team = create(:team)
    sender = team.sender_addresses.create!(email: "new@example.com", verified: true, ses_status: "verified")
    sequence = create(:sequence, team: team)
    step = sequence.steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step copy")
    Campaign.where(id: step.campaign_id).update_all(body_markdown: "Edited before")

    Sequence.find(sequence.id).update!(sender_address: sender)

    assert_equal sender.id, Campaign.find(step.campaign_id).sender_address_id
  end

  test "a backing campaign without a step can be edited" do
    campaign = Campaign.create!(team: create(:team), subject: "Orphan", body_markdown: "Hi", status: "sequence")

    assert campaign.update(subject: "Changed")
  end

  test "a step whose backing campaign was edited earlier can still be saved" do
    step = create(:sequence, team: create(:team)).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Step copy")
    Campaign.where(id: step.campaign_id).update_all(body_markdown: "Edited before", body_mjml: "<mjml></mjml>")

    SequenceStep.find(step.id).update!(subject: "Welcome 2")

    assert_equal ["Welcome 2", "Step copy", nil], Campaign.find(step.campaign_id).values_at(:subject, :body_markdown, :body_mjml)
  end

  private

  # PaperTrail stores object_changes as YAML by default; round-trip it the
  # same way the History partial does. Permits the timestamp classes that
  # show up when AR auto-touches columns.
  def parse_paper_trail_changes(raw)
    return raw if raw.is_a?(Hash)
    YAML.safe_load(
      raw,
      permitted_classes: [Time, Date, DateTime, ActiveSupport::TimeWithZone, ActiveSupport::TimeZone, Symbol]
    )
  end

  test "a sent campaign's status bookkeeping still saves" do
    campaign = create(:campaign, status: "sending")

    assert campaign.update(status: "sent", sent_at: Time.current, stats: {"sent" => 1})
    assert campaign.update(stats: {"sent" => 2})
  end

  test "display_subject renders a Liquid logic subject to its generic wording" do
    @campaign.subject = '{% assign n = 0 %}{% case external_id %}{% when "584","1063" %}{% assign n = 2 %}{% endcase %}' \
      "{% if n > 1 %}Two of your posts{% else %}Which old posts{% endif %} to update before they peak"

    assert_equal "Which old posts to update before they peak", @campaign.display_subject
  end

  test "display_subject keeps output tags as written" do
    @campaign.subject = "{% if plan %}Upgrade{% else %}Hi{% endif %} {{ first_name | default: \"there\" }}"

    assert_equal "Hi {{ first_name | default: \"there\" }}", @campaign.display_subject
  end

  test "display_subject returns plain and merge-tag-only subjects unchanged" do
    @campaign.subject = "Hello {{first_name}}"
    assert_equal "Hello {{first_name}}", @campaign.display_subject
  end

  test "display_subject falls back to the raw subject when the template renders empty or breaks" do
    @campaign.subject = "{% if nothing %}only for some{% endif %}"
    assert_equal @campaign.subject, @campaign.display_subject

    @campaign.subject = "{% if %}broken"
    assert_equal @campaign.subject, @campaign.display_subject
  end

  test "label_string uses the readable subject for breadcrumbs" do
    @campaign.update!(subject: "{% if vip %}VIP news{% else %}News{% endif %}")
    @campaign.subject = "unsaved edit"

    assert_equal "News", @campaign.label_string
  end

  test "editing what a scheduled campaign sends puts it back to draft" do
    team = @campaign.team
    other_segment = team.segments.create!(name: "Other", definition: {"predicate" => "subscribed = 1"})
    changes = {
      subject: "Changed", body_markdown: "Changed body", preheader: "Changed pre",
      segment_id: other_segment.id
    }
    changes.each do |attr, value|
      campaign = team.campaigns.create!(subject: "Approved", body_markdown: "Approved body", status: "scheduled", scheduled_for: 1.day.from_now)
      campaign.update!(attr => value)
      campaign.reload
      assert_equal "draft", campaign.status, attr.to_s
      assert campaign.unscheduled_reason.present?, attr.to_s
    end
  end

  test "an edited campaign keeps a time that is still ahead, but doesn't go out then" do
    at = 1.day.from_now.change(usec: 0)
    campaign = @campaign.team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: at, all_subscribers_confirmed: true)
    campaign.update!(subject: "Changed")
    assert_equal ["draft", at], [campaign.reload.status, campaign.scheduled_for]

    ScheduledCampaignDispatchJob.perform_now(now: at + 1.minute)
    assert_equal ["draft", 0], [campaign.reload.status, campaign.deliveries.count]
  end

  test "an edit from a page that was opened before the campaign went out doesn't make it a draft" do
    campaign = @campaign.team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: 1.minute.ago)
    segment = @campaign.team.segments.create!(name: "Other", definition: {"predicate" => "subscribed = 1"})
    stale = Campaign.find(campaign.id)
    campaign.update_columns(status: "sent", sent_at: Time.current)
    stale.update(segment: segment)
    assert_equal "sent", campaign.reload.status
  end

  test "an edited campaign loses a time that has passed" do
    campaign = @campaign.team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: 1.minute.ago)
    campaign.update!(subject: "Changed")
    assert_equal ["draft", nil], [campaign.reload.status, campaign.scheduled_for]
  end

  test "changing only the time of a scheduled campaign keeps it scheduled" do
    campaign = @campaign.team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: 1.day.from_now)
    later = 2.days.from_now.change(usec: 0)
    campaign.update!(scheduled_for: later)
    assert_equal "scheduled", campaign.reload.status
    assert_equal later, campaign.scheduled_for
  end

  test "sending a scheduled campaign with edits in the same save is not reverted" do
    campaign = @campaign.team.campaigns.create!(subject: "Approved", body_markdown: "Body", status: "scheduled", scheduled_for: 1.day.from_now)
    campaign.update!(subject: "Edited", status: "sending")
    assert_equal "sending", campaign.reload.status
  end
end
