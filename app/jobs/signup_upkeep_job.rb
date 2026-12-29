# Every five minutes (config/recurring.yml): asks again for sign-ups whose email
# couldn't go out yet or whose job got lost, and deletes the ones nobody
# confirmed in time.
class SignupUpkeepJob < ApplicationJob
  queue_as :default

  AT_ONCE = 500

  def perform
    Signup.due.order(:next_try_at).limit(AT_ONCE).pluck(:id).each do |id|
      Signup.where(id: id, state: "received").update_all(next_try_at: Signup::JOB_LOST_AFTER.from_now)
      SignupJob.perform_later(id)
    end
    Signup.where(state: Signup::UNCONFIRMED, created_at: ...Signup::KEEP_UNCONFIRMED_FOR.ago)
      .in_batches(of: AT_ONCE).delete_all
  end
end
