require "test_helper"
require "rake"

class IntercomContactsImportTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("migrations:import_from_intercom")
    @task = Rake::Task["migrations:import_from_intercom"]
    @team = create(:team)
  end

  test "running it again leaves somebody who unsubscribed here unsubscribed, and says how many" do
    reader = @team.subscribers.create!(email: "reader@example.com", external_id: "u-1", subscribed: false, unsubscribed_at: 1.day.ago)
    page = {"data" => [
      {"id" => "i-1", "external_id" => "u-1", "email" => "reader@example.com", "name" => "Jane"},
      {"id" => "i-2", "external_id" => "u-2", "email" => "other@example.com"}
    ]}

    output = import(page)

    assert_includes output, "Left unsubscribed (they left here): 1\n"
    assert_includes output, "Errors: 0\n"
    assert_equal [false, "Jane"], [reader.reload[:subscribed], reader.name]
    assert_equal ["other@example.com"], @team.subscribers.subscribed.map(&:email)
  end

  private

  def import(page)
    before = ENV.to_h.slice("INTERCOM_TOKEN", "TEAM_ID")
    ENV.update("INTERCOM_TOKEN" => "none", "TEAM_ID" => @team.id.to_s)
    main = TOPLEVEL_BINDING.receiver
    main.define_singleton_method(:intercom_search) { |**| page }
    @task.reenable
    capture_io { @task.invoke }.first
  ensure
    main&.singleton_class&.send(:remove_method, :intercom_search)
    %w[INTERCOM_TOKEN TEAM_ID].each { ENV[it] = before[it] }
  end
end
