require "test_helper"

# Public signups are shadowed by a redirect unless LEWSNETTER_PUBLIC_SIGNUPS
# is set when routes load, so these tests reload routes with it on.
class RegistrationEmailVerificationTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @original_signups = ENV["LEWSNETTER_PUBLIC_SIGNUPS"]
    @original_developer_emails = ENV["DEVELOPER_EMAILS"]
    ENV["LEWSNETTER_PUBLIC_SIGNUPS"] = "true"
    ENV["DEVELOPER_EMAILS"] = "ops@lewsnetter.test"
    Rails.application.reload_routes!
  end

  teardown do
    restore_env("LEWSNETTER_PUBLIC_SIGNUPS", @original_signups)
    restore_env("DEVELOPER_EMAILS", @original_developer_emails)
    Rails.application.reload_routes!
  end

  def restore_env(key, value)
    value.nil? ? ENV.delete(key) : ENV[key] = value
  end

  def sign_up(email, **extra)
    post user_registration_path, params: {user: {email: email, password: "08h4f78hrc0ohw9f8heso", password_confirmation: "08h4f78hrc0ohw9f8heso"}.merge(extra)}
  end

  test "signing up signs the user in, unverified, and emails a verification link" do
    sign_up("new@lewsnetter.test")
    assert ActionMailer::Base.deliveries.any? { |m| m.to == ["new@lewsnetter.test"] && m.subject.start_with?("Verify your email") },
      "expected a verification email to the new address"

    user = User.find_by!(email: "new@lewsnetter.test")
    refute user.email_verified?

    follow_redirect! while response.redirect?
    assert_response :success
    assert_equal user.id, controller.current_user&.id, "the new user should be signed in"
  end

  test "signing up with the developer email gives no operator access until verified" do
    sign_up("ops@lewsnetter.test", email_verified_at: Time.current.iso8601)

    user = User.find_by!(email: "ops@lewsnetter.test")
    refute user.email_verified?, "sign-up params must not set email_verified_at"
    refute user.developer?

    get "/admin/avo"
    assert_includes [302, 404], response.status

    # The new account is signed in, so its own link works.
    get verify_email_path(token: user.email_verification_token)
    assert user.reload.developer?
  end
end
