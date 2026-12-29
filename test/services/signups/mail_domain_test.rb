require "test_helper"

class Signups::MailDomainTest < ActiveSupport::TestCase
  test "false only when the DNS clearly says no mail" do
    lookup = ->(code) { -> { raise Socket::ResolutionError.new("x").tap { |e| e.define_singleton_method(:error_code) { code } } } }
    found = -> { [Addrinfo.ip("192.0.2.1")] }
    none = lookup.call(Socket::EAI_NONAME)

    [
      [["mx.list.example"], none, true],
      [["."], found, false],
      [[], found, true],
      [[], none, false],
      [[], lookup.call(Socket::EAI_AGAIN), true],
      [[], -> { raise Errno::ETIMEDOUT }, true]
    ].each_with_index do |(servers, address, expected), index|
      with_dns(servers, address) { assert_equal expected, Signups::MailDomain.receives_mail?("list.example"), "case #{index}" }
    end
  end

  test "a DNS that fails asks for the address instead" do
    with_dns(-> { raise Resolv::ResolvError }, -> { [Addrinfo.ip("192.0.2.1")] }) { assert Signups::MailDomain.receives_mail?("list.example") }
  end

  private

  def with_dns(servers, address)
    dns = Object.new
    dns.define_singleton_method(:timeouts=) { |_| }
    dns.define_singleton_method(:getresources) do |*|
      (servers.respond_to?(:call) ? servers.call : servers).map { Resolv::DNS::Resource::IN::MX.new(10, Resolv::DNS::Name.create((it == ".") ? "." : "#{it}.")) }
    end
    open, getaddrinfo = Resolv::DNS.method(:open), Addrinfo.method(:getaddrinfo)
    Resolv::DNS.define_singleton_method(:open) { |*, &block| block.call(dns) }
    Addrinfo.define_singleton_method(:getaddrinfo) { |*, **| address.call }
    yield
  ensure
    Resolv::DNS.define_singleton_method(:open, open)
    Addrinfo.define_singleton_method(:getaddrinfo, getaddrinfo)
  end
end
