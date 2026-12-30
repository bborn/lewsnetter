require "test_helper"

class ClearStripeMessagesJobTest < ActiveSupport::TestCase
  Message = Webhooks::Incoming::StripeWebhook

  # Looks at the bytes in the database file.
  self.use_transactional_tests = false

  setup { Message.delete_all }
  teardown { Message.delete_all }

  def arrived(id, at, name: "made-up name", **columns)
    data = {id: id, object: "event", type: "charge.refunded", created: at.to_i, data: {object: {id: "ch_1", billing_details: {name: name}}, previous_attributes: {}}}
    Message.create!(data: data, created_at: at, verified_at: at, **columns)
  end

  test "after 30 days a message keeps its id, type and date, handled or not" do
    old = arrived("evt_1", 31.days.ago, processed_at: 31.days.ago)
    stuck = arrived("evt_2", 31.days.ago)
    recent = arrived("evt_3", 29.days.ago)
    before = recent.data
    2.times { ClearStripeMessagesJob.perform_now }

    assert_equal({"id" => "evt_1", "type" => "charge.refunded", "created" => old.created_at.to_i}, old.reload.data)
    assert_equal %w[id type created], stuck.reload.data.keys
    assert_equal before, recent.reload.data
    assert old.processed?
  end

  test "nothing of it stays in the database file" do
    names = %w[Zanzibarus Quetzalon].map { "#{it} #{SecureRandom.hex(3000)}" }
    # One of a few hundred bytes and one too big for a page.
    messages = [arrived("evt_1", 31.days.ago, name: names.first.first(60)), arrived("evt_2", 31.days.ago, name: names.last)]
    messages.each(&:mark_processed)
    assert_match(/Zanzibarus/n, file)
    ClearStripeMessagesJob.perform_now
    refute_match(/Zanzibarus|Quetzalon/n, file)
    names.last.scan(/.{40}/).each { |part| refute_includes file, part }
    assert_equal 0, Message.connection.select_value("PRAGMA secure_delete")
  end

  test "messages that came after don't leave a copy of the old ones" do
    names = 40.times.map { "Ploughwick#{it.to_s.rjust(3, "0")}" }
    names.each_with_index { |name, i| arrived("evt_#{i}", 31.days.ago, name: "#{name} " * (i % 3 * 60 + 1)).mark_processed }
    10.times { arrived("evt_new_#{it}", 1.day.ago, name: "n" * 3000) }
    ClearStripeMessagesJob.perform_now
    assert_empty names.select { file.include?(it) }
  end

  private

  def file
    Message.connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    File.binread(Message.connection_db_config.database)
  end
end
