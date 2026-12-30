require "test_helper"

class Account::EmailSendingSetupControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
  end

  teardown do
    # Restore any class-level stubs the helpers installed.
    if Ses::Verifier.method_defined?(:_orig_call)
      Ses::Verifier.class_eval do
        alias_method :call, :_orig_call
        remove_method :_orig_call
      end
    end
    if Ses::DomainIdentityCreator.method_defined?(:_orig_call)
      Ses::DomainIdentityCreator.class_eval do
        alias_method :call, :_orig_call
        remove_method :_orig_call
      end
    end
    if Ses::DomainIdentityChecker.method_defined?(:_orig_call)
      Ses::DomainIdentityChecker.class_eval do
        alias_method :call, :_orig_call
        remove_method :_orig_call
      end
    end
  end

  test "show renders the credentials step for an unconfigured team" do
    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_match(/Connect Amazon SES/i, @response.body)
    # Loops-aesthetic header on every step.
    assert_select "h1", {text: "Set up sending", count: 1}
    assert_select "title", /Set up sending/
  end

  test "show renders the domain step once credentials are verified" do
    @team.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIA",
      encrypted_secret_access_key: "s",
      status: "verified"
    )
    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_match(/Sending domain/i, @response.body)
    assert_match(/Company postal address/i, @response.body)
    # CAN-SPAM hint line.
    assert_match(/CAN-SPAM/i, @response.body)
    # Nothing suggests that campaigns work without one, but the form lets you.
    assert_match "your campaigns can't go out without one", CGI.unescapeHTML(@response.body)
    assert_select "label", text: /optional/, count: 0
    assert_select "textarea[name='team_ses_configuration[physical_postal_address]']:not([required])"
    # Loops-style subdomain advice.
    assert_match(/recommend a subdomain/i, @response.body)
  end

  test "show renders the verify_domain step once a pending domain exists" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    domain = @team.create_ses_domain!(domain: "hey.example.com", status: "pending")
    domain.dkim_token_list = %w[tokenA tokenB tokenC]
    domain.save!

    get account_team_setup_email_sending_path(@team)
    assert_response :success
    # All three CNAMEs render with the right host pattern.
    assert_match("tokenA._domainkey.hey.example.com", @response.body)
    assert_match("tokenA.dkim.amazonses.com", @response.body)
    assert_match("tokenC._domainkey.hey.example.com", @response.body)
    # DMARC tip is present.
    assert_match("_dmarc.hey.example.com", @response.body)
  end

  test "submit_domain persists the domain, postal address, and calls the identity creator" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    stub_domain_identity_creator_ok!

    post account_team_setup_domain_email_sending_path(@team), params: {
      team_ses_domain: {domain: "hey.example.com"},
      team_ses_configuration: {physical_postal_address: "123 Sand Hill Road, Menlo Park, CA 94025"}
    }
    assert_redirected_to account_team_setup_email_sending_path(@team)

    @team.reload
    assert_equal "hey.example.com", @team.ses_domain.domain
    assert_equal "pending", @team.ses_domain.status
    assert_equal "123 Sand Hill Road, Menlo Park, CA 94025", @team.ses_configuration.physical_postal_address
  end

  test "a failed domain registration can be retried after reloading setup" do
    with_ses_client do |client|
      client.stub_responses(:create_email_identity, "LimitExceededException")
      post account_team_setup_domain_email_sending_path(@team), params: {team_ses_domain: {domain: "hey.example.com"}}
      assert_response :unprocessable_entity

      get account_team_setup_email_sending_path(@team)
      assert_response :success
      assert_select 'input[name="team_ses_domain[domain]"][value="hey.example.com"]'
    end
  end

  test "a domain SES no longer knows can be submitted again" do
    with_ses_client do |client|
      domain = @team.create_ses_domain!(domain: "hey.example.com", status: "pending")
      domain.update!(dkim_token_list: %w[a b c])
      client.stub_responses(:get_email_identity, "NotFoundException")

      get account_team_setup_domain_status_email_sending_path(@team)
      assert_equal "unverified", JSON.parse(@response.body)["state"]

      get account_team_setup_email_sending_path(@team)
      assert_response :success
      assert_select 'input[name="team_ses_domain[domain]"][value="hey.example.com"]'
    end
  end

  test "submit_domain stores postal address even when domain is blank" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")

    post account_team_setup_domain_email_sending_path(@team), params: {
      team_ses_domain: {domain: ""},
      team_ses_configuration: {physical_postal_address: "PO Box 42, San Francisco, CA"}
    }
    assert_response :unprocessable_entity
    assert_equal "PO Box 42, San Francisco, CA",
      @team.reload.ses_configuration.physical_postal_address
    assert_nil @team.reload.ses_domain
  end

  test "submit_domain re-renders with an inline error for an invalid hostname" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")

    post account_team_setup_domain_email_sending_path(@team), params: {
      team_ses_domain: {domain: "not a domain"},
      team_ses_configuration: {physical_postal_address: ""}
    }
    assert_response :unprocessable_entity
    assert_match(/hostname/i, flash[:alert] || @response.body)
  end

  test "domain_status returns the current state as JSON and triggers a check" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    domain = @team.create_ses_domain!(domain: "hey.example.com", status: "pending")
    domain.dkim_token_list = %w[a b c]
    domain.save!

    stub_domain_checker_state!("verified") do |stubbed_domain|
      stubbed_domain.update!(status: "verified", verified_at: Time.current)
    end

    get account_team_setup_domain_status_email_sending_path(@team)
    assert_response :success
    body = JSON.parse(@response.body)
    assert_equal "verified", body["state"]
    assert body["checked"]
  end

  test "domain_status returns no_domain when team has not submitted one yet" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    get account_team_setup_domain_status_email_sending_path(@team)
    assert_response :success
    assert_equal "no_domain", JSON.parse(@response.body)["state"]
  end

  test "show renders the test step once domain is verified" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified",
      verified_at: 1.hour.ago)

    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_match(/Send a test/i, @response.body)
    assert_match("noreply@hey.example.com", @response.body)
  end

  test "show names the verified sender the test will actually use" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified")
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified",
      verified_at: 1.hour.ago)
    @team.sender_addresses.create!(email: "marketing@hey.example.com", verified: true, ses_status: "verified")

    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_match("marketing@hey.example.com", @response.body)
    assert_no_match("noreply@hey.example.com", @response.body)
  end

  test "show renders the done step after a test send" do
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified",
      last_test_sent_at: 1.minute.ago, physical_postal_address: "1 Main St, Austin, TX 78701")
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified",
      verified_at: 1.hour.ago)

    get account_team_setup_email_sending_path(@team)
    assert_response :success
    assert_select "h2", "You're set up to send."
  end

  test "the last page asks for a missing postal address before it says you're set up" do
    @team.create_ses_configuration!(region: "us-east-1", encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s",
      status: "verified", last_test_sent_at: 1.minute.ago)
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified", verified_at: 1.hour.ago)

    get account_team_setup_email_sending_path(@team)
    assert_select "h2", "One thing left: your postal address"
    assert_no_match(/You're set up to send/, @response.body)
    link = css_select("a").find { it.text == "Add your postal address" }["href"]

    get link
    assert_select "textarea##{URI(link).fragment}"
    patch account_team_email_sending_path(@team), params: {team_ses_configuration: {physical_postal_address: "1 Main St, Austin, TX 78701"}}
    get account_team_setup_email_sending_path(@team)
    assert_select "h2", "You're set up to send."
  end

  test "submitting an already-verified SES domain provisions a sender so send_test succeeds" do
    with_ses_client do |client|
      submit_verified_domain
      assert_test_sent_from(client, "noreply@hey.example.com")
    end
  end

  test "a pending address on the domain does not block wizard setup" do
    pending = @team.sender_addresses.create!(email: "marketing@hey.example.com", verified: false, ses_status: "pending")
    with_ses_client do |client|
      submit_verified_domain
      assert @team.sender_addresses.exists?(email: "noreply@hey.example.com", verified: true)
      assert_test_sent_from(client, "noreply@hey.example.com")
      refute pending.reload.verified?
    end
  end

  test "resuming step four recovers a previously verified domain with no sender" do
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified")
    with_ses_client do |client|
      get account_team_setup_email_sending_path(@team)
      assert_response :success
      assert_match(/Send a test/, response.body)
      assert_test_sent_from(client, "noreply@hey.example.com")
    end
  end

  test "resuming step four leaves the sender unprovisioned if SES no longer verifies the domain" do
    @team.create_ses_domain!(domain: "hey.example.com", status: "verified")
    with_ses_client(verification_status: "PENDING") do |client|
      post account_team_setup_test_email_sending_path(@team)
      assert_redirected_to account_team_setup_email_sending_path(@team)
      assert_equal "pending", @team.ses_domain.reload.status
      assert_empty @team.sender_addresses
      assert_empty client.api_requests.select { |request| request[:operation_name] == :send_email }
    end
  end

  test "a campaign can be sent once the wizard's test send succeeds" do
    with_ses_client(configuration_sets: []) do |client|
      submit_verified_domain
      assert_test_sent_from(client, "noreply@hey.example.com")

      @team.ses_configuration.update!(physical_postal_address: "123 Main St, Austin, TX 78701")
      campaign = @team.campaigns.create!(sender_address: @team.sender_addresses.first, subject: "Hello",
        body_markdown: "Hi#{EMAIL_FOOTER}", plain_text_only: true)
      subscriber = @team.subscribers.create!(email: "reader@example.com", subscribed: true)
      result = SesSender.send_bulk(campaign: campaign, subscribers: [subscriber])

      assert_nil result.refusal
      assert_empty result.failed.map { |failure| failure[:error] }
      assert_equal 1, result.message_ids.size
      assert_equal 1, client.api_requests.count { |request| request[:operation_name] == :get_configuration_set }
    end
  end

  test "the test step reports a configuration set the credentials may not create" do
    with_ses_client(configuration_sets: []) do |client|
      submit_verified_domain
      client.stub_responses(:create_configuration_set,
        Aws::SESV2::Errors::AccessDeniedException.new(nil, "not authorized to perform: ses:CreateConfigurationSet"))

      post account_team_setup_test_email_sending_path(@team)

      assert_response :unprocessable_entity
      assert_match "not authorized to perform: ses:CreateConfigurationSet", response.body
      assert_nil @team.ses_configuration.reload.last_test_sent_at
    end
  end

  test "the credentials step shows the IAM policy from the SES docs" do
    documented = Rails.root.join("docs/setup-ses.md").read[/```json\n(.*?)```/m, 1]

    get account_team_setup_email_sending_path(@team)

    assert_equal policy_actions(documented), policy_actions(css_select("pre").first.text)
  end

  private

  def policy_actions(json)
    JSON.parse(json).fetch("Statement").flat_map { |statement| statement.fetch("Action") }.sort
  end

  # `configuration_sets` are the sets the account has. Like SES, the client
  # refuses to look up or send through any other.
  def with_ses_client(verification_status: "SUCCESS", configuration_sets: ["lewsnetter-default"])
    @team.create_ses_configuration!(region: "us-east-1",
      encrypted_access_key_id: "AKIA", encrypted_secret_access_key: "s", status: "verified")
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    client.stub_responses(:create_email_identity, "AlreadyExistsException")
    client.stub_responses(:get_email_identity, verification_status: verification_status,
      dkim_attributes: {status: verification_status, tokens: %w[a b c]})
    require_set = ->(name, response) {
      next response if name.nil? || configuration_sets.include?(name)
      Aws::SESV2::Errors::NotFoundException.new(nil, "Configuration set <#{name}> does not exist.")
    }
    client.stub_responses(:get_configuration_set, ->(context) { require_set.call(context.params[:configuration_set_name], {}) })
    client.stub_responses(:create_configuration_set, ->(context) {
      configuration_sets << context.params[:configuration_set_name]
      {}
    })
    client.stub_responses(:send_email, ->(context) { require_set.call(context.params[:configuration_set_name], {message_id: "msg-test-1"}) })
    original = Ses::ClientFor.method(:call)
    Ses::ClientFor.define_singleton_method(:call) { |_team, **| client }
    begin
      yield client
    ensure
      Ses::ClientFor.define_singleton_method(:call, original)
    end
  end

  def submit_verified_domain
    post account_team_setup_domain_email_sending_path(@team), params: {
      team_ses_domain: {domain: "hey.example.com"},
      team_ses_configuration: {physical_postal_address: ""}
    }
    assert_redirected_to account_team_setup_email_sending_path(@team)
  end

  def assert_test_sent_from(client, expected_from)
    post account_team_setup_test_email_sending_path(@team)
    assert_redirected_to account_team_setup_email_sending_path(@team)
    assert_nil flash[:alert]
    sends = client.api_requests.select { |request| request[:operation_name] == :send_email }
    assert_equal [expected_from], sends.map { |request| request[:params][:from_email_address] }
    assert_not_nil @team.ses_configuration.reload.last_test_sent_at
  end

  def stub_domain_identity_creator_ok!
    result_proc = ->(ses_domain) {
      ses_domain.update!(status: "pending", last_verification_requested_at: Time.current)
      ses_domain.dkim_token_list = %w[a b c]
      ses_domain.save!
      Ses::DomainIdentityCreator::Result.new(
        ok: true, status: "pending", message: "ok", ses_domain: ses_domain
      )
    }
    Ses::DomainIdentityCreator.class_eval do
      alias_method :_orig_call, :call unless method_defined?(:_orig_call)
      define_method(:call) {
        result_proc.call(@ses_domain)
      }
    end
  end

  def stub_domain_checker_state!(state, &mutator)
    Ses::DomainIdentityChecker.class_eval do
      alias_method :_orig_call, :call unless method_defined?(:_orig_call)
      define_method(:call) {
        mutator&.call(@ses_domain)
        Ses::DomainIdentityChecker::Result.new(ok: true, state: state, ses_domain: @ses_domain)
      }
    end
  end
end
