require "test_helper"
require "open3"

class HtmlEscapeTest < ActiveSupport::TestCase
  test "the JavaScript escape tests pass" do
    output, status = Open3.capture2e("node", "--test", Rails.root.join("test/javascript/html_escape.test.mjs").to_s, chdir: Rails.root.to_s)
    assert status.success?, output
  end
end
