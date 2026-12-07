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

  def test_destroy_deletes_by_id_by_default
    request = stub_delete("42").to_return(status: 204)

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_requested request
  end

  def test_destroy_deletes_by_the_configured_external_id
    LewsnetterRails.configuration.external_id_method = :uuid
    request = stub_delete("u-1").to_return(status: 204)

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_requested request
  end

  def test_external_ids_are_escaped_in_the_path
    {"a b" => "a%20b", "user#1" => "user%231", "x?y" => "x%3Fy", "org/7" => "org%2F7"}.each do |external_id, escaped|
      request = stub_delete(escaped).to_return(status: 204)

      LewsnetterRails::Client.new.delete(external_id: external_id)

      assert_requested request
    end
  end

  def test_destroy_logs_a_network_failure
    output = StringIO.new
    LewsnetterRails.configuration.logger = Logger.new(output)
    stub_delete("42").to_raise(Faraday::ConnectionFailed.new("connection refused"))

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_match(/WARN.*delete failed for DeleteTest::User#42: connection refused/, output.string)
  end

  def test_destroy_tolerates_a_timeout_without_a_logger
    LewsnetterRails.configuration.logger = nil
    request = stub_delete("42").to_timeout

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_requested request
  end

  def test_destroy_still_reports_missing_configuration
    LewsnetterRails.configuration.team_slug = nil

    assert_raises(LewsnetterRails::ConfigurationError) do
      User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete
    end
  end

  def test_destroy_logs_an_http_failure
    output = StringIO.new
    LewsnetterRails.configuration.logger = Logger.new(output)
    stub_delete("42").to_return(status: 503)

    User.new(id: 42, uuid: "u-1").enqueue_lewsnetter_delete

    assert_match(/WARN.*delete failed for DeleteTest::User#42: .*503/, output.string)
  end

  private

  def stub_delete(path_segment)
    stub_request(:delete, "#{BASE}/api/v1/teams/#{SLUG}/subscribers/by_external_id/#{path_segment}")
  end
end
