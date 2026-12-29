require "test_helper"

class UserEmailVerificationTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  setup do
    @original_developer_emails = ENV["DEVELOPER_EMAILS"]
    ENV["DEVELOPER_EMAILS"] = "ops@lewsnetter.test"
  end

  teardown do
    if @original_developer_emails.nil?
      ENV.delete("DEVELOPER_EMAILS")
    else
      ENV["DEVELOPER_EMAILS"] = @original_developer_emails
    end
  end

  test "an unverified user on the developer email is not a developer" do
    user = create(:user, email: "ops@lewsnetter.test", email_verified: false)
    refute user.email_verified?
    refute user.developer?
  end

  test "a verified user on the developer email is a developer" do
    user = create(:user, email: "ops@lewsnetter.test", email_verified: false)
    user.verify_email!
    assert user.reload.developer?
  end

  test "changing the email clears verification and drops developer access" do
    user = create(:user, email: "ops@lewsnetter.test")
    assert user.developer?

    user.email = "someone-else@lewsnetter.test"
    refute user.developer?, "an unsaved email change should not keep operator access"
    user.save!

    assert_nil user.reload.email_verified_at
    refute user.developer?

    # Changing back to the operator address still needs a fresh verification.
    user.update!(email: "ops@lewsnetter.test")
    refute user.reload.developer?
  end

  test "a verified user who changes their email to the developer email is not a developer" do
    user = create(:user, email: "someone@lewsnetter.test")
    user.update!(email: "ops@lewsnetter.test")
    refute user.reload.email_verified?
    refute user.developer?
  end

  test "an email change saved from a stale copy still clears a verification made meanwhile" do
    user = create(:user, email_verified: false)
    stale = User.find(user.id)
    user.verify_email!

    stale.update!(email: "ops@lewsnetter.test")
    assert_nil stale.reload.email_verified_at
    refute stale.developer?
  end

  test "verifying from a stale copy does nothing once the email has changed" do
    user = create(:user, email_verified: false)
    stale = User.find(user.id)
    user.update!(email: "ops@lewsnetter.test")

    refute stale.verify_email!
    refute user.reload.email_verified?
    refute user.developer?
  end

  test "email_verified_at cannot be mass-assigned" do
    assert_raises(ActiveModel::UnknownAttributeError) do
      User.new(email: "x@lewsnetter.test", email_verified_at: Time.current)
    end

    user = create(:user, email_verified: false)
    assert_raises(ActiveModel::UnknownAttributeError) do
      user.update(email_verified_at: Time.current)
    end
    refute user.reload.email_verified?
    assert_raises(NoMethodError) { user.email_verified_at = Time.current }
  end

  test "a verification email goes out on signup" do
    assert_emails 1 do
      create(:user, email: "new@lewsnetter.test", email_verified: false)
    end
    mail = ActionMailer::Base.deliveries.last
    assert_equal ["new@lewsnetter.test"], mail.to
    assert_match %r{/verify_email\?token=}, mail.text_part.body.to_s
  end

  test "a verification email goes out when the email changes" do
    user = create(:user)
    ActionMailer::Base.deliveries.clear
    user.update!(email: "changed@lewsnetter.test")
    # Devise also sends its "Email Changed" notice to the old address.
    verification = ActionMailer::Base.deliveries.select { |m| m.subject.start_with?("Verify your email") }
    assert_equal [["changed@lewsnetter.test"]], verification.map(&:to)
    assert_emails 0 do
      user.update!(first_name: "Unrelated")
    end
  end

  test "no verification email for an already verified user" do
    assert_emails 0 do
      create(:user)
    end
  end

  test "the verification token is tied to the email and stops working once used" do
    user = create(:user, email_verified: false)
    token = user.email_verification_token
    assert_equal user, User.find_by_token_for(:email_verification, token)

    user.verify_email!
    assert_nil User.find_by_token_for(:email_verification, token)

    other = create(:user, email_verified: false)
    old_token = other.email_verification_token
    other.update!(email: "moved@lewsnetter.test")
    assert_nil User.find_by_token_for(:email_verification, old_token)
  end
end
