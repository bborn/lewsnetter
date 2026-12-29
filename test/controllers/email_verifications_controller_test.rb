require "test_helper"

class EmailVerificationsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActionMailer::TestHelper

  setup { Rails.cache.clear }
  teardown { Rails.cache.clear }

  test "the link verifies the email once" do
    user = create(:onboarded_user, email_verified: false)
    token = user.email_verification_token
    sign_in user

    get verify_email_path(token: token)
    assert_redirected_to edit_account_user_path(user)
    assert_match "verified", flash[:notice]
    assert user.reload.email_verified?

    verified_at = user.email_verified_at
    get verify_email_path(token: token)
    assert_match "expired or was already used", flash[:alert]
    assert_equal verified_at, user.reload.email_verified_at
  end

  test "the link needs a session, and works after signing in" do
    user = create(:onboarded_user, email_verified: false)
    token = user.email_verification_token

    get verify_email_path(token: token)
    assert_redirected_to new_user_session_path
    refute user.reload.email_verified?, "an unauthenticated GET (e.g. a link scanner) must not verify"

    post user_session_path, params: {user: {email: user.email, password: "08h4f78hrc0ohw9f8heso"}}
    assert_redirected_to verify_email_path(token: token)
    follow_redirect!
    assert user.reload.email_verified?
  end

  test "a link for another account does not verify it" do
    squatter = create(:onboarded_user, email: "ops@lewsnetter.test", email_verified: false)
    operator = create(:onboarded_user)
    sign_in operator

    get verify_email_path(token: squatter.email_verification_token)
    assert_match "different account", flash[:alert]
    refute squatter.reload.email_verified?
  end

  test "an expired link does not verify" do
    user = create(:onboarded_user, email_verified: false)
    token = user.email_verification_token
    sign_in user

    travel User::EMAIL_VERIFICATION_EXPIRES_IN + 1.minute do
      get verify_email_path(token: token)
    end
    refute user.reload.email_verified?
    assert_match "expired", flash[:alert]
  end

  test "a tampered or missing token does not verify" do
    user = create(:onboarded_user, email_verified: false)
    token = user.email_verification_token
    sign_in user

    get verify_email_path(token: token.reverse)
    refute user.reload.email_verified?

    get verify_email_path(token: "#{token}x")
    refute user.reload.email_verified?

    get verify_email_path
    refute user.reload.email_verified?
  end

  test "a link sent before an email change does not verify the new address" do
    user = create(:onboarded_user, email_verified: false)
    token = user.email_verification_token
    user.update!(email: "moved@lewsnetter.test")
    sign_in user

    get verify_email_path(token: token)
    refute user.reload.email_verified?
  end

  test "resend needs a signed-in user" do
    post resend_email_verification_path
    assert_redirected_to new_user_session_path
  end

  test "resend sends a new link and is rate limited" do
    user = create(:onboarded_user, email_verified: false)
    sign_in user

    assert_emails EmailVerificationsController::RESEND_LIMIT do
      EmailVerificationsController::RESEND_LIMIT.times do
        post resend_email_verification_path
        assert_redirected_to edit_account_user_path(user)
        assert_match "We sent a new verification link", flash[:notice]
      end
    end

    assert_emails 0 do
      post resend_email_verification_path
    end
    assert_redirected_to edit_account_user_path(user)
    assert_match "try again in an hour", flash[:alert]
  end

  test "resend does nothing for a verified user" do
    user = create(:onboarded_user)
    sign_in user
    assert_emails 0 do
      post resend_email_verification_path
    end
    assert_match "already verified", flash[:notice]
  end

  test "account settings show the verification box only while unverified" do
    user = create(:onboarded_user, email_verified: false)
    sign_in user
    get edit_account_user_path(user)
    assert_response :success
    assert_select "button", text: "Send a new link"

    user.verify_email!
    get edit_account_user_path(user)
    assert_select "button", text: "Send a new link", count: 0
  end

  test "the account settings form cannot set email_verified_at" do
    user = create(:onboarded_user, email_verified: false)
    sign_in user
    patch account_user_path(user), params: {user: {first_name: "New", email_verified_at: Time.current.iso8601}}
    assert_equal "New", user.reload.first_name
    refute user.email_verified?
  end
end
