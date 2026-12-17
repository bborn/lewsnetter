# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"

class EntryPointTest < Minitest::Test
  GEM_ROOT = File.expand_path("..", __dir__)

  # Bundler.require does `require "lewsnetter-rails"`, so that name has to
  # define LewsnetterRails in a fresh process (issue #273).
  def test_requiring_the_gem_name_loads_the_gem
    out, status = Open3.capture2e(
      RbConfig.ruby, "-I", File.join(GEM_ROOT, "lib"),
      "-e", 'require "lewsnetter-rails"; print defined?(LewsnetterRails::ActsAsSubscriber).inspect'
    )

    assert status.success?, out
    assert_equal '"constant"', out
  end

  def test_gemspec_packages_the_entry_point
    spec = Gem::Specification.load(File.join(GEM_ROOT, "lewsnetter-rails.gemspec"))

    assert_includes spec.files, "lib/lewsnetter-rails.rb"
  end
end
