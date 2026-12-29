# frozen_string_literal: true

require "test_helper"
require "open3"

class BrandTokensTest < ActiveSupport::TestCase
  test "the colour variables" do
    output, status = Open3.capture2e("node", "--test", Rails.root.join("test/javascript/brand_tokens.test.mjs").to_s, chdir: Rails.root.to_s)
    assert status.success?, output
  end
end
