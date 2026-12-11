require "test_helper"

# Verifier tests stub Ses::ClientFor.call by overriding the singleton method
# during the test block, then restoring it. Doing this without WebMock or
# Mocha keeps the dependency footprint small.
class Ses::VerifierTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @team.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIATEST",
      encrypted_secret_access_key: "supersecret",
      status: "unconfigured"
    )
  end

  teardown do
    if Ses::ClientFor.singleton_class.method_defined?(:_orig_call)
      Ses::ClientFor.singleton_class.class_eval do
        alias_method :call, :_orig_call
        remove_method :_orig_call
      end
    end
  end

  test "returns verified status with quota + identities on success" do
    client = stub_ses_client
    client.stub_responses(:get_account, production_access_enabled: true,
      send_quota: {max_24_hour_send: 50_000.0, sent_last_24_hours: 1234.0})
    client.stub_responses(:list_email_identities, email_identities: [
      {identity_name: "newsletter@example.com", identity_type: "EMAIL_ADDRESS", sending_enabled: true, verification_status: "SUCCESS"}
    ])

    result = Ses::Verifier.new(team: @team).call
    assert_equal "verified", result.status
    assert_equal false, result.sandbox # production_access_enabled was true
    assert_equal 50_000, result.quota_max
    assert_equal 1234, result.quota_sent
    assert_equal 1, result.identities.size
    assert_equal "newsletter@example.com", result.identities.first[:identity]
    assert_nil result.error
  end

  test "reports sandbox when production access is disabled" do
    client = stub_ses_client
    client.stub_responses(:get_account, production_access_enabled: false)
    client.stub_responses(:list_email_identities, email_identities: [])

    result = Ses::Verifier.new(team: @team).call
    assert_equal true, result.sandbox
    assert_empty result.identities
  end

  test "lists identities from every page including after an empty page" do
    client = stub_ses_client
    client.stub_responses(:list_email_identities,
      {email_identities: [{identity_name: "example.com", identity_type: "DOMAIN", sending_enabled: true, verification_status: "SUCCESS"}], next_token: "second"},
      {email_identities: [], next_token: "third"},
      {email_identities: [{identity_name: "news@example.com", identity_type: "EMAIL_ADDRESS", sending_enabled: false, verification_status: "PENDING"}]})

    result = Ses::Verifier.new(team: @team).call

    assert_equal "verified", result.status
    assert_equal [
      {identity: "example.com", type: "DOMAIN", verified: true, verification_status: "SUCCESS"},
      {identity: "news@example.com", type: "EMAIL_ADDRESS", verified: false, verification_status: "PENDING"}
    ], result.identities
    requests = client.api_requests.select { |request| request[:operation_name] == :list_email_identities }
    assert_equal [nil, "second", "third"], requests.map { |request| request[:params][:next_token] }
  end

  test "an error on a later identity page fails verification" do
    client = stub_ses_client
    client.stub_responses(:list_email_identities,
      {email_identities: [{identity_name: "example.com"}], next_token: "second"},
      "BadRequestException")

    result = Ses::Verifier.new(team: @team).call

    assert_equal "failed", result.status
    assert_predicate result.error, :present?
    assert_empty result.identities
  end

  test "returns failed status with error message on SES error" do
    error = Aws::SESV2::Errors::ServiceError.new(nil, "Invalid credentials")
    stub_ses_client.stub_responses(:get_account, error)

    result = Ses::Verifier.new(team: @team).call
    assert_equal "failed", result.status
    assert_match(/Invalid credentials/, result.error)
    assert_equal [], result.identities
  end

  test "returns unconfigured status when team has no credentials" do
    @team.ses_configuration.update!(
      encrypted_access_key_id: nil,
      encrypted_secret_access_key: nil
    )
    result = Ses::Verifier.new(team: @team).call
    assert_equal "unconfigured", result.status
    assert_match(/has no SES configured/, result.error)
  end

  private

  def stub_ses_client
    client = Aws::SESV2::Client.new(region: "us-east-1", stub_responses: true)
    Ses::ClientFor.singleton_class.class_eval do
      alias_method :_orig_call, :call unless method_defined?(:_orig_call)
      define_method(:call) { |_team| client }
    end
    client
  end
end
