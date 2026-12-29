require "test_helper"

class ImportSubscribersJobTest < ActiveJob::TestCase
  setup do
    @team = create(:team)
    @import = Subscribers::Import.new(team: @team)
    @import.csv.attach(
      io: File.open(Rails.root.join("test/fixtures/files/sample_subscribers.csv")),
      filename: "sample_subscribers.csv",
      content_type: "text/csv"
    )
    @import.save!
  end

  test "imports valid rows and reports per-row errors" do
    assert_difference "@team.subscribers.count", 8 do
      ImportSubscribersJob.perform_now(@import.id)
    end

    @import.reload
    assert_equal "completed", @import.status
    assert_equal 10, @import.processed
    assert_equal 10, @import.total_rows
    assert_equal 8, @import.created_count
    assert_equal 1, @import.updated_count, "ext-001 should be matched + updated"
    assert_equal 1, @import.error_count, "row with no external_id and no email should error"
    assert_not_nil @import.started_at
    assert_not_nil @import.finished_at
    assert @import.errors_log.is_a?(Array)
    assert_equal 1, @import.errors_log.size
  end

  test "two imports run at a time, and other jobs still get a thread" do
    queue = ActiveJob::QueueAdapters::SolidQueueAdapter.new
    imports = 3.times.map { ImportSubscribersJob.new(@import.id).tap { |job| queue.enqueue(job) } }
    queue.enqueue(other = DeleteTeamJob.new(0))
    ready = -> { SolidQueue::ReadyExecution.joins(:job).pluck("solid_queue_jobs.active_job_id") }
    assert_equal [*imports.first(2), other].map(&:job_id).sort, ready.call.sort

    process = SolidQueue::Process.register(kind: "Worker", pid: 1, name: "test-worker")
    SolidQueue::ReadyExecution.claim("default", 1, process.id).each(&:perform)
    assert_equal [*imports.last(2), other].map(&:job_id).sort, ready.call.sort

    worker = Rails.application.config_for(:queue)[:workers].find { it[:queues].include?("default") }
    assert_operator worker[:threads], :>, ImportSubscribersJob.concurrency_limit + ReadBrandJob.concurrency_limit
  end

  test "upsert by external_id updates existing subscriber" do
    @team.subscribers.create!(external_id: "ext-001", email: "old@example.com", name: "Old Name")

    ImportSubscribersJob.perform_now(@import.id)

    sub = @team.subscribers.find_by(external_id: "ext-001")
    # The CSV has ext-001 twice; the second occurrence with alice-renamed@example.com
    # should be the final state.
    assert_equal "alice-renamed@example.com", sub.email
    assert_equal "Alice Renamed", sub.name
  end

  test "folds unknown columns into custom_attributes" do
    ImportSubscribersJob.perform_now(@import.id)

    alice = @team.subscribers.find_by(email: "alice-renamed@example.com")
    assert_equal "growth", alice.custom_attributes["plan"]
    assert_equal "Acme Corp", alice.custom_attributes["company"]
  end

  test "stores list attributes as arrays, like the API and MCP do" do
    existing = @team.subscribers.create!(external_id: "r1", email: "r1@example.com",
      custom_attributes: {"plan" => "pro", "legacy_tags" => "x,y"})
    import = Subscribers::Import.new(team: @team)
    import.csv.attach(
      io: StringIO.new(%(external_id,email,feature_tags,city\nr1,r1@example.com,"billing,crm","Paris, France"\n)),
      filename: "lists.csv", content_type: "text/csv"
    )
    import.save!

    ImportSubscribersJob.perform_now(import.id)

    assert_equal({"plan" => "pro", "legacy_tags" => "x,y", "feature_tags" => %w[billing crm], "city" => "Paris, France"},
      existing.reload.custom_attributes)
  end

  test "parses subscribed booleans across true/false/yes/no" do
    ImportSubscribersJob.perform_now(@import.id)

    assert_equal true, @team.subscribers.find_by(external_id: "ext-006").subscribed
    assert_equal false, @team.subscribers.find_by(external_id: "ext-008").subscribed
    assert_equal false, @team.subscribers.find_by(external_id: "ext-003").subscribed
  end

  test "marks import as failed and re-raises if csv attachment is missing" do
    begin
      Subscribers::Import.create!(team: @team, csv: nil)
    rescue
      nil
    end
    # Validation prevents missing csv on create; simulate a record whose blob
    # vanished out from under it.
    import = Subscribers::Import.new(team: @team)
    import.csv.attach(io: StringIO.new("email\n"), filename: "x.csv")
    import.save!
    import.csv.purge

    ImportSubscribersJob.perform_now(import.id)
    import.reload
    assert_equal "failed", import.status
    assert_match(/No CSV attachment/, import.notes.to_s)
  end

  def import_csv(csv, team: @team)
    import = Subscribers::Import.new(team: team)
    import.csv.attach(io: StringIO.new(csv), filename: "emails.csv", content_type: "text/csv")
    import.save!
    import
  end

  test "imported emails are stored lowercase" do
    ImportSubscribersJob.perform_now(import_csv("email,name\n Jane@Example.com ,Jane\n").id)

    assert_equal ["jane@example.com"], @team.subscribers.pluck(:email)
  end

  test "an import matches an existing lowercase subscriber whatever the capitals" do
    existing = @team.subscribers.create!(email: "jane@example.com", name: "Old")
    import = import_csv("email,name\nJane@Example.com,Jane\nJANE@EXAMPLE.COM,Jane Doe\n")

    assert_no_difference -> { @team.subscribers.count } do
      ImportSubscribersJob.perform_now(import.id)
    end

    assert_equal "Jane Doe", existing.reload.name
    assert_equal 2, import.reload.updated_count
    assert_equal 0, import.created_count
  end

  test "an import matches a legacy subscriber stored with capitals" do
    legacy = create_legacy_subscriber(@team, "Jane@Example.com", name: "Old")

    ["jane@example.com", "Jane@Example.com", "JANE@EXAMPLE.COM"].each do |typed|
      assert_no_difference -> { @team.subscribers.count } do
        ImportSubscribersJob.perform_now(import_csv("email,name\n#{typed},New\n").id)
      end
      assert_equal "New", legacy.reload.name, typed
      legacy.update_columns(name: "Old")
    end
  end

  test "an import updates the oldest of a legacy and a lowercase duplicate" do
    legacy = create_legacy_subscriber(@team, "Jane@Example.com", name: "Old")
    newer = @team.subscribers.create!(email: "jane@example.com", name: "Newer")

    assert_no_difference -> { @team.subscribers.count } do
      ImportSubscribersJob.perform_now(import_csv("email,name\njane@example.com,Updated\n").id)
    end

    assert_equal "Updated", legacy.reload.name
    assert_equal "Newer", newer.reload.name
    assert_equal "jane@example.com", legacy.email
  end

  test "an import doesn't match another team's subscriber" do
    other = create(:team)
    other_sub = other.subscribers.create!(email: "jane@example.com", name: "Theirs")
    create_legacy_subscriber(other, "Joe@Example.com", name: "Theirs too")

    assert_difference -> { @team.subscribers.count }, 2 do
      ImportSubscribersJob.perform_now(import_csv("email,name\nJane@Example.com,Mine\njoe@example.com,Mine\n").id)
    end

    assert_equal "Theirs", other_sub.reload.name
  end

  test "a new row for an address that unsubscribed starts unsubscribed" do
    @team.subscribers.create!(email: "jane@example.com", subscribed: false, unsubscribed_at: 1.day.ago)

    assert_difference -> { @team.subscribers.count }, 1 do
      ImportSubscribersJob.perform_now(import_csv("external_id,email,subscribed\napp-1,Jane@Example.com,true\n").id)
    end

    assert_not @team.subscribers.find_by(external_id: "app-1")[:subscribed]
  end
end
