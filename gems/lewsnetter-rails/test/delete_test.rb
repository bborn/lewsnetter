# frozen_string_literal: true

require "test_helper"

class DeleteTest < LewsnetterTest
  # Enough of a model for the after_commit declarations.
  class User
    def self.after_commit(*, **)
    end

    include LewsnetterRails::ActsAsSubscriber

    acts_as_lewsnetter_subscriber mapper: "UserMapper"

    attr_reader :id, :uuid

    def initialize(id:, uuid:)
      @id = id
      @uuid = uuid
    end
  end

  def test_destroy_enqueues_a_delete_by_id_by_default
    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_enqueued_with(job: LewsnetterRails::DeleteJob, args: [{external_id: "42"}])
  end

  def test_destroy_enqueues_a_delete_by_the_configured_external_id
    LewsnetterRails.configuration.external_id_method = :uuid

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_enqueued_with(job: LewsnetterRails::DeleteJob, args: [{external_id: "u-1"}])
  end

  def test_destroy_enqueues_nothing_when_disabled
    LewsnetterRails.configuration.enabled = false

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_no_enqueued_jobs
  end

  def test_destroy_does_not_call_lewsnetter_inline
    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_not_requested :delete, /lewsnetter\.test/
  end

  def test_job_deletes_the_subscriber
    request = stub_delete("42").to_return(status: 204)

    perform_enqueued_jobs { User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete }

    assert_requested request
  end

  def test_external_ids_are_escaped_in_the_path
    {"a b" => "a%20b", "user#1" => "user%231", "x?y" => "x%3Fy", "org/7" => "org%2F7"}.each do |external_id, escaped|
      request = stub_delete(escaped).to_return(status: 204)

      LewsnetterRails::Client.new.delete(external_id: external_id)

      assert_requested request
    end
  end

  def test_job_retries_a_network_failure
    stub_delete("42").to_raise(Faraday::ConnectionFailed.new("connection refused"))

    LewsnetterRails::DeleteJob.perform_now(external_id: "42")

    assert_enqueued_with(job: LewsnetterRails::DeleteJob, args: [{external_id: "42"}])
  end

  def test_job_retries_a_timeout
    stub_delete("42").to_timeout

    LewsnetterRails::DeleteJob.perform_now(external_id: "42")

    assert_enqueued_with(job: LewsnetterRails::DeleteJob, args: [{external_id: "42"}])
  end

  def test_job_retries_a_server_error
    stub_delete("42").to_return(status: 503)

    LewsnetterRails::DeleteJob.perform_now(external_id: "42")

    assert_enqueued_with(job: LewsnetterRails::DeleteJob, args: [{external_id: "42"}])
  end

  def test_job_gives_up_after_five_attempts
    request = stub_delete("42").to_return(status: 503)

    LewsnetterRails::DeleteJob.perform_now(external_id: "42")
    error = assert_raises(LewsnetterRails::TransportError) do
      4.times { ActiveJob::Base.execute(queue_adapter.enqueued_jobs.pop) }
    end

    assert_equal 503, error.status
    assert_requested request, times: 5
    assert_no_enqueued_jobs
  end

  def test_job_treats_an_absent_subscriber_as_deleted
    request = stub_delete("42").to_return(status: 404)

    LewsnetterRails::DeleteJob.perform_now(external_id: "42")

    assert_requested request
    assert_no_enqueued_jobs
  end

  def test_job_reports_missing_configuration
    LewsnetterRails.configuration.team_slug = nil

    assert_raises(LewsnetterRails::ConfigurationError) do
      LewsnetterRails::DeleteJob.perform_now(external_id: "42")
    end
    assert_no_enqueued_jobs
  end

  private

  def stub_delete(path_segment)
    stub_request(:delete, "#{BASE}/api/v1/teams/#{SLUG}/subscribers/by_external_id/#{path_segment}")
  end
end
