require "test_helper"

class SequencesHelperTest < ActionView::TestCase
  include SequencesHelper

  test "a share under 1 never prints as 100%" do
    assert_equal "99.6%", sequence_pct(0.996, digits: 0)
    assert_equal "99.96%", sequence_pct(0.9996)
    assert_equal "100%", sequence_pct(1.0)
  end
end
