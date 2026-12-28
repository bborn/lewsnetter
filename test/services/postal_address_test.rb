require "test_helper"

class PostalAddressTest < ActiveSupport::TestCase
  test "recognises a US postal address however a footer lays it out" do
    [
      "123 Main St, Austin, TX 78701",
      "123 Main Street\nSuite 400\nAustin, Texas 78701-1234",
      "Acme Inc. | 9 W 57th St | New York, NY 10019 | Unsubscribe",
      "P.O. Box 9, Reno, NV 89501",
      "PO Box 77\nSt. Paul, MN\n55101",
      "One Market Plaza, San Francisco, CA 94105",
      "500\u00a0Oak Ave,\u00a0Portland,\u00a0OR\u00a097205",
      "12\u200c3 Main St, Aus\u200btin, TX 787\u200c01"
    ].each { |text| assert PostalAddress.us_address?(text), "should count: #{text.inspect}" }
  end

  test "text without a full US address doesn't count" do
    [
      "", nil,
      "Hi there, thanks for reading.",
      "Austin, TX",
      "Austin, TX 78701",
      "Order 78701 has shipped",
      "Save 20% in 2026 or call 512-555-0100",
      "Our 5 tips are in 12345 inboxes",
      "10 Downing Street, London SW1A 2AA"
    ].each { |text| refute PostalAddress.us_address?(text), "should not count: #{text.inspect}" }
  end

  test "finds a saved address in the text even when its wording differs" do
    saved = "123 Sand Hill Road,\nMenlo Park, CA 94025"
    assert PostalAddress.include?("Acme, 123 Sand Hill Rd., Menlo Park, California 94025", saved)
    assert PostalAddress.include?("Acme · 10 Downing Street · London · SW1A 2AA", "10 Downing Street, London SW1A 2AA")
    assert PostalAddress.include?("Find us at Haus am See, Berlin.", "Haus am See\nBerlin")

    refute PostalAddress.include?("Party at 500 Oak Ave, Austin, TX 78701", saved)
    refute PostalAddress.include?("Berlin has a Haus", "Haus am See\nBerlin")
    refute PostalAddress.include?("anything", nil)
    refute PostalAddress.include?("anything", " \n")
  end

  test "one_line joins the lines of a saved address" do
    assert_equal "1 Main St, Suite 2, Austin, TX 78701", PostalAddress.one_line("1 Main St,\r\n  Suite 2\n\nAustin, TX 78701\n")
    assert_nil PostalAddress.one_line(" \n ")
  end
end
