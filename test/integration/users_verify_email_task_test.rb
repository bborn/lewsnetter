require "test_helper"
require "rake"

class UsersVerifyEmailTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("users:verify_email")
    @task = Rake::Task["users:verify_email"]
    @task.reenable
  end

  test "marks the user verified, matching the email case-insensitively" do
    user = create(:user, email: "ops@lewsnetter.test", email_verified: false)
    assert_output(/Verified ops@lewsnetter.test/) { @task.invoke(" OPS@lewsnetter.test ") }
    assert user.reload.email_verified?
  end

  test "aborts for an unknown email" do
    assert_raises(SystemExit) do
      capture_io { @task.invoke("nobody@lewsnetter.test") }
    end
  end
end
