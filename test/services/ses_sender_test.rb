require "test_helper"

class SesSenderTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @sender = @team.sender_addresses.create!(
      email: "from@example.com", name: "Sender", verified: true, ses_status: "verified"
    )
    @template = @team.email_templates.create!(
      name: "T", mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>Hi#{EMAIL_FOOTER_MJML}</mj-text></mj-column></mj-section></mj-body></mjml>"
    )
    @campaign = @team.campaigns.create!(
      email_template: @template,
      sender_address: @sender,
      subject: "Hello",
      body_mjml: @template.mjml_body,
      status: "draft"
    )
    @s1 = @team.subscribers.create!(email: "a@example.com", external_id: "ses-a", subscribed: true)
    @s2 = @team.subscribers.create!(email: "b@example.com", external_id: "ses-b", subscribed: true)
  end

  test "returns empty result for empty audience" do
    result = SesSender.send_bulk(campaign: @campaign, subscribers: [])
    assert_equal [], result.message_ids
    assert_equal [], result.failed
  end

  test "preview_identity is refused outside a single unsaved preview recipient" do
    other_team = create(:team)
    stranger = other_team.subscribers.create!(email: "x@example.com", external_id: "x", subscribed: true)
    stand_in = Subscriber.new(team: @team, email: "author@example.com", subscribed: true)

    assert_raises(ArgumentError) { SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2], preview_identity: @s1) }
    assert_raises(ArgumentError) { SesSender.send_bulk(campaign: @campaign, subscribers: [@s2], preview_identity: @s1) }
    assert_raises(ArgumentError) { SesSender.send_bulk(campaign: @campaign, subscribers: [stand_in], preview_identity: stranger) }
    assert_equal 0, @campaign.deliveries.count
  end

  test "a suppressed address stored with surrounding spaces or capitals is not mailed" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    Suppression.suppress(team: @team, email: "blocked@example.com", reason: "complaint")
    padded = [" blocked@example.com", "blocked@example.com ", "\tBlocked@Example.com\n"].map.with_index do |email, i|
      @team.subscribers.create!(email: email, external_id: "padded-#{i}", subscribed: true)
    end

    result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, *padded])

    assert_equal padded, result.suppressed
    assert_equal 1, result.message_ids.size
    assert_equal %w[suppressed], padded.flat_map { it.deliveries.pluck(:status) }.uniq
  ensure
    Rails.application.config.ses_client = original
  end

  test "refuses subscribers from another team" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    outsider = create(:team).subscribers.create!(email: "outsider@other.test", subscribed: true)
    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, outsider])
      assert_equal 1, result.message_ids.size
      assert_equal [outsider], result.failed.map { |f| f[:subscriber] }
      refute Delivery.exists?(subscriber_id: outsider.id)
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "refuses to send from another team's sender address" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    other_sender = create(:team).sender_addresses.create!(
      email: "ceo@other.example", name: "Other", verified: true, ses_status: "verified"
    )
    @campaign.update_column(:sender_address_id, other_sender.id)
    begin
      result = SesSender.send_bulk(campaign: @campaign.reload, subscribers: [@s1, @s2])
      assert_equal [], result.message_ids
      assert_equal [@s1, @s2], result.failed.map { |f| f[:subscriber] }
      refute Delivery.exists?(campaign_id: @campaign.id)
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "stub mode returns one message id per subscriber" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2])
      assert_equal 2, result.message_ids.size
      assert_empty result.failed
      assert(result.message_ids.all? { |id| id.start_with?("stub-") })
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "stub mode records a Delivery row per subscriber with the synthetic id" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      assert_difference -> { Delivery.count }, 2 do
        SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2])
      end

      d1 = Delivery.find_by(subscriber: @s1)
      assert_not_nil d1
      assert_equal "sent", d1.status
      assert_not_nil d1.sent_at
      assert d1.ses_message_id.start_with?("stub-")
      assert_equal @campaign, d1.campaign
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "render failures record a failed Delivery row" do
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub

    # Test-only override: swap CampaignRenderer#call to raise. We restore the
    # original alias in ensure so the swap doesn't leak across tests.
    CampaignRenderer.class_eval do
      alias_method :__orig_call_for_test__, :call
      define_method(:call) { raise "boom" }
    end

    begin
      result = nil
      assert_difference -> { Delivery.count }, 1 do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1])
      end

      assert_empty result.message_ids
      assert_equal 1, result.failed.size
      delivery = Delivery.find_by(subscriber: @s1)
      assert_equal "failed", delivery.status
      assert_nil delivery.ses_message_id
      assert_includes delivery.error_message, "render_failed"
    ensure
      Rails.application.config.ses_client = original
      CampaignRenderer.class_eval do
        alias_method :call, :__orig_call_for_test__
        remove_method :__orig_call_for_test__
      end
    end
  end

  # Swaps Ses::ClientFor.call to return the provided fake client so we can
  # exercise the non-stub code path without touching AWS. Restored in ensure.
  def with_fake_ses_client(fake_client)
    original_global = Rails.application.config.ses_client
    Rails.application.config.ses_client = nil
    Ses::ClientFor.singleton_class.class_eval do
      alias_method :__orig_call_for_test__, :call
      define_method(:call) { |_team, **| fake_client }
    end
    yield
  ensure
    Rails.application.config.ses_client = original_global
    Ses::ClientFor.singleton_class.class_eval do
      alias_method :call, :__orig_call_for_test__
      remove_method :__orig_call_for_test__
    end
  end

  test "real SES path records a sent Delivery row with the returned message id" do
    fake_response = Struct.new(:message_id).new("0100ses-real-id-1")
    fake_client = Object.new
    fake_client.define_singleton_method(:send_email) { |**_args| fake_response }

    with_fake_ses_client(fake_client) do
      assert_difference -> { Delivery.count }, 1 do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1])
        assert_equal ["0100ses-real-id-1"], result.message_ids
      end

      d = Delivery.find_by(ses_message_id: "0100ses-real-id-1")
      assert_not_nil d
      assert_equal "sent", d.status
      assert_equal @s1, d.subscriber
    end
  end

  test "subscriber on the suppression list is skipped and gets a 'suppressed' Delivery row" do
    Suppression.create!(team: @team, email: @s1.email, reason: "hard_bounce", source: "General")

    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      result = nil
      # Two subscribers: @s1 is suppressed, @s2 is not. Expect one stub send +
      # one suppressed delivery row (so total Delivery count goes up by 2).
      assert_difference -> { Delivery.count }, 2 do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2])
      end

      assert_equal 1, result.message_ids.size, "only @s2 should have been sent"
      assert_equal [@s1], result.suppressed, "suppressed list must call out the skipped subscriber"
      assert_empty result.failed

      suppressed_delivery = Delivery.find_by(subscriber: @s1)
      assert_equal "suppressed", suppressed_delivery.status
      assert_nil suppressed_delivery.ses_message_id
      assert_nil suppressed_delivery.sent_at
      assert_equal "address on suppression list", suppressed_delivery.error_message

      sent_delivery = Delivery.find_by(subscriber: @s2)
      assert_equal "sent", sent_delivery.status
      assert sent_delivery.ses_message_id.start_with?("stub-")
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "suppression check is case-insensitive on the suppression-list email" do
    # Suppression normalizes to lowercase; subscriber stores as-typed. The
    # filter must catch a mismatched-casing pair so an operator who pastes
    # "Foo@Example.com" gets matched against "foo@example.com" subscribers.
    capsy = @team.subscribers.create!(email: "Capsy@example.com", external_id: "cap", subscribed: true)
    Suppression.create!(team: @team, email: "capsy@example.com", reason: "manual")

    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [capsy])
      assert_empty result.message_ids
      assert_equal [capsy], result.suppressed
      delivery = Delivery.find_by(subscriber: capsy)
      assert_equal "suppressed", delivery.status
    ensure
      Rails.application.config.ses_client = original
    end
  end

  test "SES rejection records a failed Delivery row with the error message" do
    fake_client = Object.new
    fake_client.define_singleton_method(:send_email) { |**_args| raise StandardError, "SES said no" }

    with_fake_ses_client(fake_client) do
      result = nil
      assert_difference -> { Delivery.count }, 1 do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1])
      end

      assert_empty result.message_ids
      assert_equal 1, result.failed.size

      d = Delivery.find_by(subscriber: @s1)
      assert_equal "failed", d.status
      assert_nil d.ses_message_id
      assert_equal "SES said no", d.error_message
    end
  end

  def capture_send_args(subscribers)
    captured = []
    fake_client = Object.new
    fake_client.define_singleton_method(:send_email) do |**args|
      captured << args
      Struct.new(:message_id).new("rt-#{captured.size}")
    end
    with_fake_ses_client(fake_client) do
      SesSender.send_bulk(campaign: @campaign, subscribers: subscribers)
    end
    captured
  end

  test "quotes the sender display name in the From address" do
    @sender.update!(name: "June \"J\" \\ Team\r\nNews")
    assert_equal "\"June \\\"J\\\" \\\\ Team News\" <#{@sender.email}>", capture_send_args([@s1]).first[:from_email_address]
  end

  test "uses the bare email when the sender has no display name" do
    @sender.update!(name: " ")
    assert_equal @sender.email, capture_send_args([@s1]).first[:from_email_address]
  end

  test "campaign send sets Reply-To when the sender address has one" do
    @sender.update!(reply_to: "support@example.com")
    args = capture_send_args([@s1, @s2])
    assert_equal 2, args.size
    args.each { |a| assert_equal ["support@example.com"], a[:reply_to_addresses] }
  end

  test "campaign send omits Reply-To when the sender address has none" do
    args = capture_send_args([@s1])
    assert_equal 1, args.size
    refute args.first.key?(:reply_to_addresses)
  end

  test "test send (unsaved stand-in subscriber) sets Reply-To when present" do
    @sender.update!(reply_to: "support@example.com")
    stand_in = Subscriber.new(team: @team, email: "me@example.com", name: "Me", subscribed: true, custom_attributes: {})
    args = capture_send_args([stand_in])
    assert_equal ["support@example.com"], args.first[:reply_to_addresses]
  end

  test "test send (unsaved stand-in subscriber) omits Reply-To when blank" do
    stand_in = Subscriber.new(team: @team, email: "me@example.com", name: "Me", subscribed: true, custom_attributes: {})
    args = capture_send_args([stand_in])
    refute args.first.key?(:reply_to_addresses)
  end

  test "plain_text_only campaign sends a text-only SES body with no HTML part" do
    @campaign.update!(plain_text_only: true, body_markdown: "Just text#{EMAIL_FOOTER}", body_mjml: nil, email_template: nil)

    captured = nil
    fake_client = Object.new
    fake_client.define_singleton_method(:send_email) do |**args|
      captured = args
      Struct.new(:message_id).new("plain-1")
    end

    with_fake_ses_client(fake_client) do
      SesSender.send_bulk(campaign: @campaign, subscribers: [@s1])
    end

    body = captured.dig(:content, :simple, :body)
    assert body.key?(:text), "expected a text part"
    refute body.key?(:html), "plain-text campaign must omit the HTML part"
    assert body.dig(:text, :data).start_with?("Just text\n\nUnsubscribe: https://")
  end

  def headers_of(args)
    args.dig(:content, :simple, :headers).to_h { |h| [h[:name], h[:value]] }
  end

  test "a marketing email carries one-click unsubscribe headers with the link it shows" do
    @team.create_ses_configuration!(unsubscribe_host: "email.brand.example")
    args = capture_send_args([@s1, @s2])

    [@s1, @s2].zip(args).each do |subscriber, sent|
      headers = headers_of(sent)
      assert_equal "List-Unsubscribe=One-Click", headers["List-Unsubscribe-Post"]
      url = headers["List-Unsubscribe"][/\A<(https:\/\/email\.brand\.example\/unsubscribe\/[^>]+)>\z/, 1]
      assert url, "expected one HTTPS link, got #{headers["List-Unsubscribe"]}"
      assert_equal subscriber, GlobalID::Locator.locate_signed(url.split("/").last, for: "unsubscribe")
      assert_includes Nokogiri::HTML5(sent.dig(:content, :simple, :body, :html, :data)).css("a").map { it["href"] }, url
      # SES limits: printable ASCII, name and value together at most 996.
      assert_match(/\A[ -~]*\z/, headers["List-Unsubscribe"])
      assert_operator headers["List-Unsubscribe"].length + "List-Unsubscribe".length, :<=, 996
    end
  end

  test "a test of a draft without a sender comes from the address used last" do
    stand_in = -> { Subscriber.new(team: @team, email: "author@example.com", subscribed: true) }
    draft = @team.campaigns.create!(email_template: @template, subject: "New", body_markdown: "Hi")
    from = lambda do |people = [stand_in.call]|
      client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: {send_email: {message_id: "id"}})
      result = with_fake_ses_client(client) { SesSender.send_bulk(campaign: draft, subscribers: people) }
      [client.api_requests.map { it[:params].slice(:from_email_address, :reply_to_addresses).values }.flatten, result.refusal]
    end
    assert_equal [[%("Sender" <from@example.com>)], nil], from.call, "the only one"

    newer = @team.sender_addresses.create!(email: "news@example.com", reply_to: "ruth@example.com", verified: true)
    @team.sender_addresses.create!(email: "waiting@example.com", verified: false)
    @campaign.update!(sent_at: 2.days.ago)
    assert_equal [[%("Sender" <from@example.com>)], nil], from.call
    @team.campaigns.create!(subject: "Later", body_markdown: "Hi", sender_address: newer, sent_at: 1.day.ago)
    assert_equal [%w[news@example.com ruth@example.com], nil], from.call
    assert_nil draft.reload.sender_address_id

    assert_equal [[], CampaignSendCheck::NO_SENDER], from.call([@s1]), "a subscriber only hears from the sender someone chose"
    assert_equal 0, draft.deliveries.count
    step = create(:sequence, team: @team, sender_address: nil).steps.create!(delay_minutes: 0, subject: "Welcome", body_markdown: "Hi")
    draft, letter = step.campaign, draft
    assert_equal [[], CampaignSendCheck::NO_SEQUENCE_SENDER], from.call([@s1])
    draft = letter
    @team.sender_addresses.update_all(verified: false)
    assert_equal [[], CampaignSendCheck::NO_TEST_SENDER], from.call
  end

  test "the SES client accepts the headers" do
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: {send_email: {message_id: "real-shape"}})
    with_fake_ses_client(client) do
      assert_equal ["real-shape"], SesSender.send_bulk(campaign: @campaign, subscribers: [@s1]).message_ids
    end
    sent = client.api_requests.last[:params][:content][:simple][:headers]
    assert_equal %w[List-Unsubscribe List-Unsubscribe-Post], sent.map { it[:name] }
  end

  test "a transactional sequence step has no unsubscribe headers and isn't held to the content rules" do
    sequence = create(:sequence, team: @team, transactional: true, sender_address: @sender)
    step = sequence.steps.create!(delay_minutes: 0, subject: "Your receipt", body_markdown: "Thanks")
    @campaign = step.campaign

    args = capture_send_args([@s1])
    assert_equal 1, args.size
    refute args.first[:content][:simple].key?(:headers)

    sequence.update!(transactional: false)
    @campaign = Campaign.find(@campaign.id)
    assert_empty capture_send_args([@s2])
  end

  test "one person's own details fail their email, not the campaign" do
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: {send_email: {message_id: "ok"}})
    others = %w[c d].map { |name| @team.subscribers.create!(email: "#{name}@example.com", external_id: "ses-#{name}", subscribed: true) }
    {
      ["{{ bio | raw }}", {bio: "#{"<div>" * 300}Hi#{"</div>" * 300}"}] => "nested too deeply",
      ["{% for i in (1..seats) %}{% endfor %}", {seats: 200_000}] => "do too much work"
    }.each do |(tag, details), error|
      @campaign.deliveries.delete_all
      @campaign.update!(body_mjml: @template.mjml_body.sub('<a href="{{unsubscribe_url}}">', %(#{tag} <a href="{{unsubscribe_url}}">)))
      @s1.update!(custom_attributes: details)

      assert_empty CampaignSendCheck.new(@campaign).problems, "the first recipient is #{@s1.email}"
      with_fake_ses_client(client) do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, *others])
        assert_equal [2, [@s1], []], [result.message_ids.size, result.failed.pluck(:subscriber), result.refused], error
        assert_includes result.failed.first[:error], error
      end
    end
  end

  test "HTML nested too deeply for everyone is held back" do
    @campaign.update!(body_mjml: @template.mjml_body.sub('<a href="{{unsubscribe_url}}">', %(#{"<div>" * 300}<a href="{{unsubscribe_url}}">)))
    assert_equal [CampaignSendCheck::TOO_DEEP], CampaignSendCheck.new(@campaign).problems
  end

  test "a tag with hundreds of attributes is still tracked" do
    @campaign.update!(body_mjml: @template.mjml_body.sub('<a href="{{unsubscribe_url}}">', '{{ bio | raw }} <a href="{{unsubscribe_url}}">'))
    @s1.update!(custom_attributes: {bio: "<b #{(1..500).map { |i| "data-a#{i}=\"1\"" }.join(" ")}>Hi</b>"})
    delivery = Delivery.create!(campaign: @campaign, subscriber: @s1, status: "sent")
    html = CampaignRenderer.new(campaign: @campaign, subscriber: @s1, delivery: delivery).call.html
    assert_includes html, "data-a500"
    assert_includes html, delivery.tracking_token
  end

  test "an email without an unsubscribe link stops the batch and leaves no Delivery behind" do
    # Shown to everyone except people on the free plan.
    @campaign.update!(body_mjml: @template.mjml_body.sub('<a href="{{unsubscribe_url}}">Unsubscribe</a>',
      '{% unless plan == "free" %}<a href="{{unsubscribe_url}}">Unsubscribe</a>{% endunless %}'))
    @s2.update!(custom_attributes: {plan: "free"})
    s3 = @team.subscribers.create!(email: "c@example.com", external_id: "ses-c", subscribed: true)

    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: {send_email: {message_id: "ok"}})
    with_fake_ses_client(client) do
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2, s3])
      assert_equal ["ok"], result.message_ids
      assert_equal [@s2, s3], result.refused
      assert_equal CampaignSendCheck::NO_UNSUBSCRIBE_LINK, result.refusal
      assert_empty result.failed
    end
    assert_equal 1, client.api_requests.size
    assert_equal [@s1.id], @campaign.deliveries.pluck(:subscriber_id)
  end

  test "a test send goes out without the link and address" do
    @campaign.update!(body_mjml: "<mjml><mj-body><mj-section><mj-column><mj-text>Draft</mj-text></mj-column></mj-section></mj-body></mjml>")
    stand_in = Subscriber.new(team: @team, email: "me@example.com", name: "Me", subscribed: true, custom_attributes: {})
    assert_equal 1, capture_send_args([stand_in]).size
  end

  test "without SES nothing is reported as sent outside development and test" do
    in_production do
      assert_no_difference -> { Delivery.count } do
        result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2])
        assert_empty result.message_ids
        assert_equal [@s1, @s2], result.refused
        assert_equal CampaignSendCheck::NO_SES, result.refusal
      end
    end
  end

  # Two runs racing over the same subscriber: the unique index lets only one
  # Delivery row exist, and the loser must not send.
  test "skips a subscriber whose delivery row for this campaign already exists" do
    @campaign.deliveries.create!(subscriber: @s1, status: "sent", ses_message_id: "other-run", sent_at: Time.current)

    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub
    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [@s1, @s2])
      assert_equal 1, result.message_ids.size
      assert_equal [@s1], result.already_delivered
      assert_equal 1, @campaign.deliveries.where(subscriber: @s1).count
      assert_equal 1, @campaign.deliveries.where(subscriber: @s2).count
    ensure
      Rails.application.config.ses_client = original
    end
  end

  # An SES account that has these configuration sets. Like SES, it refuses to
  # look up or send through any other. The IAM policy doesn't allow `denied`.
  def ses_account(sets: [], denied: [])
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true, retry_limit: 0)
    %i[get_configuration_set create_configuration_set send_email].each do |operation|
      client.stub_responses(operation, ->(context) {
        name = context.params[:configuration_set_name]
        if denied.include?(operation)
          next Aws::SESV2::Errors::AccessDeniedException.new(nil, "not authorized to perform: #{operation}")
        end
        sets << name if operation == :create_configuration_set
        if sets.exclude?(name)
          next Aws::SESV2::Errors::NotFoundException.new(nil, "Configuration set <#{name}> does not exist.")
        end
        (operation == :send_email) ? {message_id: SecureRandom.uuid} : {}
      })
    end
    client
  end

  # Sends to one subscriber the way a job does, with freshly loaded records,
  # and returns why that didn't work, or nil.
  def send_problem(client, subscriber)
    with_fake_ses_client(client) do
      result = SesSender.send_bulk(campaign: Campaign.find(@campaign.id), subscribers: [subscriber])
      result.refusal || result.failed.first&.fetch(:error)
    end
  end

  def ses_operations(client)
    client.api_requests.map { |request| request[:operation_name] } - [:get_account]
  end

  def capture_log
    io = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(io)
    yield
    io.string
  ensure
    Rails.logger = original
  end

  test "the first send creates a missing configuration set and later sends don't look it up" do
    @team.create_ses_configuration!(region: "us-east-1", configuration_set_name: "team-newsletters")
    client = ses_account

    assert_nil send_problem(client, @s1)
    assert_nil send_problem(client, @s2)

    assert_equal %i[get_configuration_set create_configuration_set send_email send_email], ses_operations(client)
    assert_equal ["team-newsletters"], client.api_requests.map { |request| request[:params][:configuration_set_name] }.uniq
  end

  test "stub mode doesn't check the configuration set" do
    @team.create_ses_configuration!(region: "us-east-1")
    original = Rails.application.config.ses_client
    Rails.application.config.ses_client = :stub

    log = capture_log { SesSender.send_bulk(campaign: @campaign, subscribers: [@s1]) }

    refute_match "configuration set", log
    refute @team.ses_configuration.reload.configuration_set_checked_at?
  ensure
    Rails.application.config.ses_client = original
  end

  test "a send goes ahead when the credentials may not look up the configuration set" do
    @team.create_ses_configuration!(region: "us-east-1")
    client = ses_account(sets: ["lewsnetter-default"], denied: [:get_configuration_set])

    log = capture_log { assert_nil send_problem(client, @s1) }
    assert_nil send_problem(client, @s2)

    assert_match "can't check configuration set lewsnetter-default, sending anyway: not authorized", log
    assert_equal %i[get_configuration_set send_email send_email], ses_operations(client)
  end

  test "the configuration set is looked up again once SES says it is missing" do
    @team.create_ses_configuration!(region: "us-east-1")
    denied = [:get_configuration_set]
    client = ses_account(denied: denied)

    assert_equal "Amazon SES refused to send: Configuration set <lewsnetter-default> does not exist.", send_problem(client, @s1)
    denied.clear # the team updates its IAM policy and keeps its keys

    assert_nil send_problem(client, @s1)
  end

  test "a throttled configuration set lookup doesn't stop the send and is tried again" do
    @team.create_ses_configuration!(region: "us-east-1")
    client = ses_account(sets: ["lewsnetter-default"])
    client.stub_responses(:get_configuration_set, "TooManyRequestsException")

    assert_nil send_problem(client, @s1)
    assert_nil send_problem(client, @s2)

    assert_equal %i[get_configuration_set send_email] * 2, ses_operations(client)
  end
end
