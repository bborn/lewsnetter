require "test_helper"
require "support/swaps_methods"

class PublicFetchTest < ActiveSupport::TestCase
  include SwapsMethods

  HTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"

  # Lets a server on this machine stand in for a public one. Everything after
  # the address checks is the real thing.
  class Here < PublicFetch
    attr_reader :lookups

    def self.public_address?(_address) = true
    def parse(address) = URI.parse(address)

    def lookup(host)
      (@lookups ||= []) << host
      host.end_with?(".example") ? ["127.0.0.1"] : super
    end
  end

  # A server that answers each request with the block. Returns its address.
  def serve(host: "127.0.0.1", &answer)
    server = TCPServer.new("127.0.0.1", 0)
    (@servers ||= []) << server
    thread = Thread.new do
      loop do
        client = server.accept
        Thread.new do
          request = client.gets("\r\n\r\n")
          # A lambda that takes only the client would raise here and close the
          # connection, and the test would pass without the server's answer.
          (answer.arity == 1) ? answer.call(client) : answer.call(client, request)
        rescue SystemCallError, IOError
          nil
        ensure
          client.close
        end
      end
    rescue IOError
      nil
    end
    thread.report_on_exception = false
    "http://#{host}:#{server.addr[1]}/"
  end

  teardown { @servers&.each(&:close) }

  def get(address, fetch: Here.new, max_bytes: 100_000) = fetch.get(address, types: ["text/html"], max_bytes: max_bytes)

  def refute_opens(address, seconds: 1.5, **options)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(PublicFetch::Unreachable, address) { get(address, **options) }
    assert_equal "PublicFetch::Unreachable", error.message
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, seconds
  end

  PRIVATE = %w[
    0.0.0.0 10.0.0.1 100.64.0.1 100.100.100.200 100.127.255.255 127.0.0.1 127.8.8.8 169.254.169.254 172.16.0.1 172.31.255.255
    192.0.0.192 192.0.2.1 192.168.1.1 198.18.0.1 198.51.100.1 203.0.113.1 224.0.0.1 255.255.255.255 168.63.129.16
    :: ::1 ::ffff:127.0.0.1 ::ffff:8.8.8.8 ::127.0.0.1 64:ff9b::7f00:1 64:ff9b:1::1 fe80::1 fe80::1%eth0 fc00::1 fd00:ec2::254 fd7a:115c:a1e0::1
    ff02::1 2001::1 2001:db8::1 2002:7f00:1:: 3fff::1 100::1 fec0::1
  ].freeze

  test "knows public addresses from all the others" do
    PRIVATE.each { |address| refute PublicFetch.public_address?(address), address }
    %w[8.8.8.8 1.1.1.1 100.63.255.255 100.128.0.1 172.32.0.1 169.253.1.1 2606:4700:4700::1111 2a00:1450:4001::1].each { |address| assert PublicFetch.public_address?(address), address }
    ["", "nonsense", nil, "999.1.1.1"].each { |address| refute PublicFetch.public_address?(address), address.inspect }
  end

  test "never connects to an address that isn't public, however it is written" do
    swapping(TCPSocket, :open, ->(*) { raise "connected" }) do
      %w[http://127.0.0.1 http://127.1 http://0x7f.1 http://2130706433 http://017700000001 http://localhost http://[::1] http://[::ffff:127.0.0.1] http://[::ffff:7f00:1]
        http://169.254.169.254/latest/meta-data/ http://[fd00:ec2::254]/ http://100.100.100.200 http://192.168.0.1 http://0].each { |address| refute_opens(address, fetch: PublicFetch.new) }
    end
  end

  test "refuses anything but http and https on their own ports" do
    ["http://example.com:8080", "https://example.com:22", "https://example.com:80", "http://user:secret@example.com", "http://user@example.com", "ftp://example.com",
      "file:///etc/passwd", "gopher://example.com", "javascript:alert(1)", "http://", "http:///x", "", "//example.com", "http://exa mple.com", "http://example.com\r\nX: y"].each do |address|
      fetch = PublicFetch.new
      swapping(fetch, :lookup, ->(*) { raise "looked up #{address}" }) { refute_opens(address, fetch: fetch) }
    end
  end

  test "one private address among public ones is enough to refuse" do
    [["8.8.8.8", "127.0.0.1"], ["2606:4700:4700::1111", "fd00::1"], []].each do |addresses|
      swapping(TCPSocket, :open, ->(*) { raise "connected" }) do
        fetch = PublicFetch.new
        swapping(fetch, :lookup, ->(*) { addresses }) { refute_opens("http://example.com", fetch: fetch) }
      end
    end
  end

  test "looks a name up once and connects to exactly that address" do
    fetch = Here.new
    page = get(serve(host: "nowhere.example") { |client, request| client << HTML << "\r\n" << request[/^Host: (\S+?)(:\d+)?\r/, 1] }, fetch: fetch)

    # The name doesn't exist, so a second lookup would have failed.
    assert_equal ["nowhere.example", ["nowhere.example"]], [page.body, fetch.lookups]
  end

  test "ignores a proxy set in the environment" do
    address = serve { |client| client << HTML << "\r\nhello" }
    before = ENV["http_proxy"]
    ENV["http_proxy"] = "http://127.0.0.1:9"
    assert_equal "hello", get(address).body
  ensure
    ENV["http_proxy"] = before
  end

  test "checks every redirect again" do
    ["http://127.0.0.1/", "http://169.254.169.254/", "http://[::1]/", "file:///etc/passwd", "https://example.com:8443/", "//10.0.0.1/", "gopher://x", "http://\xFF/", "http://%FF/"].each do |target|
      first = serve { |client| client << "HTTP/1.1 302 Found\r\nLocation: #{target}\r\nContent-Length: 0\r\n\r\n" }
      # The first address is let through. The real checks run on the second.
      fetch = PublicFetch.new
      real, asked = fetch.method(:parse), 0
      fetch.define_singleton_method(:parse) { |address| ((asked += 1) == 1) ? URI.parse(address) : real.call(address) }
      looked, check = 0, fetch.method(:checked_address)
      fetch.define_singleton_method(:checked_address) { |host| ((looked += 1) == 1) ? "127.0.0.1" : check.call(host) }
      refute_opens(first, fetch: fetch)
      assert_equal 2, asked, target
    end
  end

  test "follows a few redirects, then stops" do
    hits = 0
    last = serve { |client| client << HTML << "\r\nhere" }
    assert_equal "here", get(serve { |client| client << "HTTP/1.1 301 Moved\r\nLocation: #{last}\r\nContent-Length: 0\r\n\r\n" }).body

    around = nil
    around = serve { |client| (hits += 1) && client << "HTTP/1.1 302 Found\r\nLocation: #{around}\r\nContent-Length: 0\r\n\r\n" }
    refute_opens(around)
    assert_equal PublicFetch::REDIRECTS + 1, hits
  end

  test "stops reading when there is too much, wherever it is" do
    lots = "a" * 65_536
    {
      "body" => ->(c) { c << HTML << "\r\n" and loop { c << lots } },
      "said in advance" => ->(c) { c << HTML << "Content-Length: 99999999999\r\n\r\n" and loop { c << lots } },
      "one header" => ->(c) { c << HTML << "X: " and loop { c << lots } },
      "many headers" => ->(c) { c << HTML and loop { c << "X-A: b\r\n" * 5000 } },
      "chunks" => ->(c) { c << HTML << "Transfer-Encoding: chunked\r\n\r\n" and loop { c << "1\r\na\r\n" * 5000 } },
      "one chunk" => ->(c) { c << HTML << "Transfer-Encoding: chunked\r\n\r\nffffffff\r\n" and loop { c << lots } },
      "a redirect" => ->(c) { c << "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\n\r\n" and loop { c << lots } }
    }.each_value { |answer| refute_opens(serve(&answer)) }
  end

  test "refuses the wrong type, a packed body and an error page" do
    packed = Zlib.gzip("a" * 1_000_000)
    [
      "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{}", "HTTP/1.1 200 OK\r\n\r\nno type", "HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\n\r\nno",
      "HTTP/1.1 500 Oops\r\nContent-Type: text/html\r\n\r\nno", "#{HTML}Content-Encoding: gzip\r\nContent-Length: #{packed.bytesize}\r\n\r\n".b + packed, "\xFF\x00nonsense\r\n\r\n".b
    ].each { |answer| refute_opens(serve { |client| client << answer }) }
  end

  test "gives up on a slow site, also one that sends a little at a time" do
    [->(_) { sleep 5 }, ->(c) { c << HTML and loop { c << "a" and sleep 0.05 } }, ->(c) { c << HTML << "\r\n" and loop { c << "a" and sleep 0.05 } }].each do |answer|
      refute_opens(serve(&answer), fetch: Here.new(seconds: 0.4))
    end
  end

  test "time and requests are shared by everything one reading fetches" do
    address = serve { |client| client << HTML << "\r\nhello" }
    fetch = Here.new(requests: 2)
    2.times { get(address, fetch: fetch) }
    refute_opens(address, fetch: fetch)

    fetch = Here.new(seconds: 0.2)
    get(address, fetch: fetch)
    sleep 0.25
    refute_opens(address, fetch: fetch)
  end
end
