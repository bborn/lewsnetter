require "test_helper"

class Account::SenderAddressesControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.create_ses_configuration!(
      region: "us-east-1",
      encrypted_access_key_id: "AKIATEST",
      encrypted_secret_access_key: "supersecret",
      status: "verified"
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

  test "create rejects user-supplied :verified and :ses_status, deriving them from SES" do
    install_ses_stub_returning("SUCCESS")

    post account_team_sender_addresses_url(@team), params: {
      sender_address: {
        email: "new@example.com",
        name: "New",
        # These should be dropped by strong params and overwritten by IdentityChecker.
        verified: false,
        ses_status: "hacker-supplied"
      }
    }

    assert_response :redirect
    record = SenderAddress.find_by(email: "new@example.com")
    assert record, "sender address should be created"
    assert_equal true, record.verified
    assert_equal "success", record.ses_status
  end

  test "create sets ses_status=not_in_ses when SES doesn't know the address" do
    install_ses_stub_raising(Aws::SESV2::Errors::NotFoundException.new(nil, "not found"))

    post account_team_sender_addresses_url(@team), params: {
      sender_address: {email: "stranger@example.com", name: "Stranger"}
    }

    assert_response :redirect
    record = SenderAddress.find_by(email: "stranger@example.com")
    assert_equal false, record.verified
    assert_equal "not_in_ses", record.ses_status
  end

  test "update sets and clears reply_to from the form" do
    install_ses_stub_returning("SUCCESS")
    sender_address = @team.sender_addresses.create!(email: "rt@example.com")

    patch account_sender_address_url(sender_address), params: {sender_address: {reply_to: "help@example.com"}}
    assert_response :redirect
    assert_equal "help@example.com", sender_address.reload.reply_to

    patch account_sender_address_url(sender_address), params: {sender_address: {reply_to: ""}}
    assert_response :redirect
    assert_nil sender_address.reload.reply_to
  end

  test "recheck route re-queries SES and updates the record" do
    sender_address = @team.sender_addresses.create!(
      email: "jane@example.com", name: "Jane", verified: false, ses_status: "pending"
    )
    install_ses_stub_returning("SUCCESS")

    post recheck_account_sender_address_url(sender_address)

    assert_response :redirect
    sender_address.reload
    assert_equal true, sender_address.verified
    assert_equal "success", sender_address.ses_status
  end

  test "show page renders verified status pill and recheck link when verified" do
    sender_address = @team.sender_addresses.create!(
      email: "verified@example.com", name: "V", verified: true, ses_status: "success"
    )
    get account_sender_address_url(sender_address)
    assert_response :success
    # New status pill replaces the old "Verified by SES" badge — see U12.
    assert_match(/Verified/, response.body)
    assert_match(/Re-check with SES/, response.body)
    # Verified state should NOT surface the big "Send verification email" CTA.
    assert_no_match(/Send verification email/, response.body)
  end

  test "show page renders pending status and verify CTA when unverified" do
    sender_address = @team.sender_addresses.create!(
      email: "pending@example.com", name: "P", verified: false, ses_status: "pending"
    )
    get account_sender_address_url(sender_address)
    assert_response :success
    # Status pill — pending verification (humane label via status_pill_helper).
    assert_match(/Pending verification/, response.body)
    # Primary verify CTA appears for unverified addresses (U11).
    assert_match(/Send verification email/, response.body)
  end

  test "verify_with_ses creates the email identity in SES and refreshes status" do
    sender_address = @team.sender_addresses.create!(
      email: "newbie@example.com", name: "Newbie", verified: false, ses_status: "not_in_ses"
    )
    fake = Object.new
    create_calls = []
    fake.define_singleton_method(:create_email_identity) do |args|
      create_calls << args
      Object.new
    end
    pending_status = Struct.new(:verification_status, :feedback_forwarding_status).new("PENDING")
    fake.define_singleton_method(:get_email_identity) { |_| pending_status }
    install_client_stub(fake)

    post verify_with_ses_account_sender_address_url(sender_address)

    assert_response :redirect
    assert_equal [{email_identity: "newbie@example.com"}], create_calls
    sender_address.reload
    assert_equal "pending", sender_address.ses_status
    assert_equal false, sender_address.verified
  end

  test "verify_with_ses treats AlreadyExistsException as success and rechecks" do
    sender_address = @team.sender_addresses.create!(
      email: "known@example.com", name: "K", verified: false, ses_status: "not_in_ses"
    )
    fake = Object.new
    fake.define_singleton_method(:create_email_identity) do |_args|
      raise Aws::SESV2::Errors::AlreadyExistsException.new(nil, "exists")
    end
    success_status = Struct.new(:verification_status, :feedback_forwarding_status).new("SUCCESS")
    fake.define_singleton_method(:get_email_identity) { |_| success_status }
    install_client_stub(fake)

    post verify_with_ses_account_sender_address_url(sender_address)

    assert_response :redirect
    sender_address.reload
    assert_equal true, sender_address.verified
    assert_equal "success", sender_address.ses_status
  end

  test "verify_with_ses surfaces an alert when SES is unconfigured" do
    sender_address = @team.sender_addresses.create!(
      email: "noses@example.com", name: "NS", verified: false, ses_status: "unconfigured"
    )
    Ses::ClientFor.singleton_class.class_eval do
      alias_method :_orig_call, :call unless method_defined?(:_orig_call)
      define_method(:call) { |_team| raise Ses::ClientFor::NotConfigured, "no config" }
    end

    post verify_with_ses_account_sender_address_url(sender_address)

    assert_response :redirect
    follow_redirect!
    # Unconfigured surfaces an alert flash, not a notice. Apostrophe is
    # HTML-encoded when the flash is rendered.
    assert_match(/SES credentials aren(&#39;|')t configured/i, response.body)
  end

  test "edit form omits :verified and :ses_status inputs" do
    sender_address = @team.sender_addresses.create!(
      email: "e@example.com", name: "E", verified: true, ses_status: "success"
    )
    get edit_account_sender_address_url(sender_address)
    assert_response :success
    assert_no_match(/name="sender_address\[verified\]"/, response.body)
    assert_no_match(/name="sender_address\[ses_status\]"/, response.body)
  end

  test "destroy succeeds when a campaign references the sender address" do
    sender_address = @team.sender_addresses.create!(
      email: "used@example.com", name: "Used", verified: true, ses_status: "success"
    )
    campaign = FactoryBot.create(:campaign, team: @team, sender_address: sender_address)

    assert_difference -> { SenderAddress.count }, -1 do
      delete account_sender_address_url(sender_address)
    end

    assert_redirected_to account_team_sender_addresses_url(@team)
    assert_nil campaign.reload.sender_address_id
    get account_campaign_url(campaign)
    assert_response :success
  end

  test "destroy explains that a scheduled campaign still needs its sender" do
    sender = create(:sender_address, team: @team)
    campaign = create(:campaign, team: @team, sender_address: sender, status: "scheduled",
      scheduled_for: 1.minute.ago, all_subscribers_confirmed: true)

    delete account_sender_address_url(sender)

    assert_redirected_to account_sender_address_url(sender)
    assert_match(/campaign/i, flash[:alert])
    assert_equal sender.id, campaign.reload.sender_address_id
  end

  private

  def install_ses_stub_returning(status)
    fake = Object.new
    response = Struct.new(:verification_status, :feedback_forwarding_status).new(status)
    fake.define_singleton_method(:get_email_identity) { |_| response }
    install_client_stub(fake)
  end

  def install_ses_stub_raising(error)
    fake = Object.new
    fake.define_singleton_method(:get_email_identity) { |_| raise error }
    install_client_stub(fake)
  end

  def install_client_stub(client)
    Ses::ClientFor.singleton_class.class_eval do
      alias_method :_orig_call, :call unless method_defined?(:_orig_call)
      define_method(:call) { |_team| client }
    end
  end
end
