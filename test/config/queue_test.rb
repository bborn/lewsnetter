require "test_helper"

# config/queue.yml names its queues, so a job on any other queue would wait
# forever.
class QueueConfigTest < ActiveSupport::TestCase
  WORKERS = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/queue.yml")).dig("production", "workers")

  test "some worker takes every job" do
    Rails.application.eager_load!
    served = WORKERS.flat_map { Array(it["queues"]) }
    ActiveJob::Base.descendants.reject { it.name.nil? || it.name.match?(/Test/) }.each do |job|
      # Mail asks the mailer it is for, which it only has once it's enqueued.
      mail = job <= ActionMailer::MailDeliveryJob
      queue = mail ? (ActionMailer::Base.deliver_later_queue_name || "default").to_s : job.new.queue_name
      assert_includes served, queue, "#{job.name} is on a queue no worker takes"
    end
  end

  test "sending has its own worker, and campaigns can't take all of it" do
    sending = WORKERS.find { Array(it["queues"]).include?("sequences") }
    assert_equal %w[campaigns sequences], sending["queues"]
    assert_operator Campaign::AT_ONCE, :<, sending["threads"]
    assert_nil SendCampaignJob.concurrency_limit, "a counter in the queue can be left wrong by a crash"
    assert_not_includes Array(WORKERS.first["queues"]), "sequences"
  end

  test "the database has a connection for each thread of a worker" do
    assert_operator ActiveRecord::Base.connection_pool.size, :>=, WORKERS.map { it["threads"] }.max + 2
  end
end
