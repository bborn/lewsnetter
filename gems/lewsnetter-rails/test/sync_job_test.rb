# frozen_string_literal: true

require "test_helper"

class SyncJobTest < LewsnetterTest
  SourceSubscriber = Struct.new(:id, :email) do
    def self.find(id)
      new(id, (id == 1) ? "reader@example.test" : "")
    end
  end

  class Mapper
    def self.call(record)
      {external_id: record.id.to_s, email: record.email}
    end
  end

  class SkippingMapper
    def self.call(_record)
    end
  end

  def test_rejected_row_fails_the_job_without_retrying
    receipt = {processed: 1, created: 0, updated: 0, errors: [{line: 1, error: "Email can't be blank"}]}
    request = stub_request(:post, bulk_url)
      .with(body: {external_id: "2", email: ""}.to_json)
      .to_return(status: 200, body: receipt.to_json)

    error = assert_raises(LewsnetterRails::Error) { perform_sync(id: 2) }

    assert_equal "Lewsnetter rejected the subscriber sync", error.message
    assert_requested request, times: 1
    assert_no_enqueued_jobs
  end

  def test_accepts_a_created_or_updated_row
    [[1, 0], [0, 1]].each do |created, updated|
      receipt = {"processed" => 1, "created" => created, "updated" => updated, "errors" => []}
      stub_request(:post, bulk_url).to_return(status: 200, body: receipt.to_json)

      assert_equal receipt, perform_sync
    end
  end

  def test_unreadable_summaries_fail_the_job
    ["", "<html>", "[]", "{}", {processed: 1, created: 1, updated: 0}.to_json].each do |body|
      stub_request(:post, bulk_url).to_return(status: 200, body: body)

      error = assert_raises(LewsnetterRails::Error, body) { perform_sync }

      assert_equal "Lewsnetter returned an invalid subscriber sync summary", error.message
      assert_no_enqueued_jobs
    end
  end

  def test_inconsistent_counts_fail_the_job
    receipt = {processed: 1, created: 1, updated: 1, errors: []}
    stub_request(:post, bulk_url).to_return(status: 200, body: receipt.to_json)

    error = assert_raises(LewsnetterRails::Error) { perform_sync }

    assert_equal "Lewsnetter returned an invalid subscriber sync summary", error.message
    assert_no_enqueued_jobs
  end

  def test_disabled_integration_does_not_call_the_api
    LewsnetterRails.configuration.enabled = false

    assert_nil perform_sync

    assert_not_requested :post, bulk_url
  end

  def test_nil_payload_is_skipped
    assert_nil perform_sync(mapper: SkippingMapper)

    assert_not_requested :post, bulk_url
  end

  def test_transport_failure_still_retries
    stub_request(:post, bulk_url).to_return(status: 503)

    perform_sync

    assert_enqueued_jobs 1, only: LewsnetterRails::SyncJob
  end

  private

  def perform_sync(id: 1, mapper: Mapper)
    LewsnetterRails::SyncJob.perform_now(model_class: SourceSubscriber.name, id: id, mapper: mapper.name)
  end

  def bulk_url
    "#{BASE}/api/v1/teams/#{SLUG}/subscribers/bulk"
  end
end
