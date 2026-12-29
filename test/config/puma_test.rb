# frozen_string_literal: true

require "test_helper"
require "puma"
require "puma/configuration"

class PumaTest < ActiveSupport::TestCase
  test "with nothing set, four processes and no jobs" do
    assert_equal [4, nil, 1], settings
  end

  test "any other value keeps running the jobs in a process of their own" do
    assert_equal [4, nil, 2], settings("SOLID_QUEUE_IN_PUMA" => "1")
    assert_equal [2, nil, 2], settings("SOLID_QUEUE_IN_PUMA" => "true", "WEB_CONCURRENCY" => "2")
  end

  test "async runs the jobs as threads in the only process" do
    [nil, "", "0"].each do |concurrency|
      assert_equal [0, :async, 2], settings("SOLID_QUEUE_IN_PUMA" => "async", "WEB_CONCURRENCY" => concurrency)
    end
  end

  test "async refuses to start with more processes" do
    %w[1 4 auto].each do |concurrency|
      _, message = capture_io do
        assert_raises(SystemExit) { settings("SOLID_QUEUE_IN_PUMA" => "async", "WEB_CONCURRENCY" => concurrency) }
      end
      assert_includes message, "WEB_CONCURRENCY must be 0 or left out"
    end
  end

  test "only async gets more database connections" do
    assert_equal 10, pool("RAILS_MAX_THREADS" => nil, "SOLID_QUEUE_IN_PUMA" => nil)
    assert_equal 10, pool("RAILS_MAX_THREADS" => "7", "SOLID_QUEUE_IN_PUMA" => "1")
    assert_equal 12, pool("RAILS_MAX_THREADS" => "12", "SOLID_QUEUE_IN_PUMA" => "1")
    assert_equal 30, pool("RAILS_MAX_THREADS" => nil, "SOLID_QUEUE_IN_PUMA" => "async")
    assert_equal 32, pool("RAILS_MAX_THREADS" => "7", "SOLID_QUEUE_IN_PUMA" => "async")
  end

  private

  def pool(env)
    with_env(env) do
      config = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/database.yml"))
      config.dig("production", "queue", "pool")
    end
  end

  # Workers, how the jobs run, and the number of plugins (tmp_restart is one).
  def settings(env = {})
    with_env({"SOLID_QUEUE_IN_PUMA" => nil, "WEB_CONCURRENCY" => nil}.merge(env)) do
      config = Puma::Configuration.new(config_files: [Rails.root.join("config/puma.rb").to_s])
      config.clamp
      [config.options[:workers].to_i, config.options[:solid_queue_mode], config.plugins.instance_variable_get(:@instances).size]
    end
  end

  def with_env(env)
    before = env.keys.index_with { |name| ENV[name] }
    ENV.update(env)
    yield
  ensure
    ENV.update(before)
  end
end
