require "test_helper"
require "support/fake_dns"

class LinkHostProofTest < ActiveSupport::TestCase
  include FakeDns

  HOST = "news.brand.example"

  setup do
    @team = create(:team)
    @value = LinkHostProof.record_value(@team, HOST)
  end

  test "the value is one team's for one host, and stays the same" do
    assert_match(/\Ateam-[0-9a-f]{32}\z/, @value)
    assert_equal @value, LinkHostProof.record_value(Team.find(@team.id), HOST)
    others = [LinkHostProof.record_value(create(:team), HOST), LinkHostProof.record_value(@team, "a.brand.example")]
    assert_equal 3, [@value, *others].uniq.size
    others.each do |other|
      record(HOST, other)
      assert_equal ["other", other], check
    end
  end

  test "it asks for the whole name, and finds the record in every form it can have" do
    [[@value], [%("#{@value}")], [" #{@value}\n"], [[@value.first(10), @value[10..]]], ["v=spf1 -all", "team-old", @value]].each do |values|
      record(HOST, *values)
      assert_equal ["found", nil], check, values.inspect
    end
    assert_equal ["_link-host.news.brand.example."], @asked.uniq
  end

  test "a record with another value is shown, cut off" do
    {["v=spf1 -all", "team-wrong"] => "team-wrong", ["#{@value}0"] => "#{@value}0", [@value.upcase] => @value.upcase, ["x" * 300] => "#{"x" * 97}...",
     ["\xFF<b>".b] => "\uFFFD<b>"}.each do |values, shown|
      record(HOST, *values)
      assert_equal ["other", shown], check
    end
  end

  test "nothing there, or nothing in it" do
    assert_equal ["missing", nil], check
    record(HOST, "", " \"\" ")
    assert_equal ["missing", nil], check
  end

  test "any error means no answer" do
    [Resolv::ResolvError, Resolv::ResolvTimeout, Errno::ENETUNREACH, IOError, SocketError, ArgumentError].each do |error|
      record(HOST, error)
      assert_equal ["no_answer", nil], check, error.name
    end
  end

  test "it stops after a few seconds, however many name servers stay silent" do
    @while_asking = -> { sleep 10 }
    stub_const(LinkHostProof, :LIMIT, 0.1) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal ["no_answer", nil], check
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    end
    assert_operator LinkHostProof::LIMIT, :<=, 5
  end

  test "names DNS can't hold aren't asked for" do
    ["a..example", ".a.example", "#{"a" * 64}.example", (["a" * 60] * 4).join("."), "a.example."].each do |host|
      assert_equal ["missing", nil], check(host), host
    end
    assert_empty @asked
    check("#{"a" * 63}.example")
    assert_equal 1, @asked.size
  end

  private

  def check(host = HOST) = LinkHostProof.check(@team, host).to_h.values_at(:status, :value)
end
