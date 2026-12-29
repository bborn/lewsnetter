# frozen_string_literal: true

require "net/http"

# Reads pages from the public web, at an address someone typed in.
#
# The danger is an address that leads back inside: this machine, its private
# network, or a cloud provider's metadata service. So a name is looked up once,
# every address it has must be public, and the connection goes to the address
# that was checked. Looking it up again to connect would let the answer change
# in between. Every redirect goes through the same checks.
#
# One PublicFetch is one job: its time, requests and bytes are shared by
# everything it reads.
class PublicFetch
  # The only error, whatever went wrong. It doesn't say what, so nobody can use
  # this to find out what is on our network.
  class Unreachable < StandardError; end

  Reply = Struct.new(:url, :type, :body, keyword_init: true)

  SECONDS = 15
  REQUESTS = 16
  REDIRECTS = 4
  # Headers count toward this on top of the body.
  HEADER_BYTES = 64 * 1024
  AGENT = "Mozilla/5.0 (compatible; BrandKitReader/1.0)"

  # https://www.iana.org/assignments/iana-ipv4-special-registry. The last is
  # where Azure answers its own machines.
  NOT_PUBLIC_V4 = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
    192.0.0.0/24 192.0.2.0/24 192.31.196.0/24 192.52.193.0/24 192.88.99.0/24
    192.168.0.0/16 192.175.48.0/24 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24
    224.0.0.0/4 240.0.0.0/4 168.63.129.16/32
  ].map { |range| IPAddr.new(range) }.freeze

  # Public IPv6 is all in one range. These parts of it are not ordinary
  # addresses, and some carry an IPv4 address inside.
  PUBLIC_V6 = IPAddr.new("2000::/3")
  NOT_PUBLIC_V6 = %w[2001::/23 2001:db8::/32 2002::/16 2620:4f:8000::/48 3fff::/20].map { |range| IPAddr.new(range) }.freeze

  def self.public_address?(address)
    ip = IPAddr.new(address.to_s.split("%").first)
    return NOT_PUBLIC_V4.none? { |range| range.include?(ip) } if ip.ipv4?

    PUBLIC_V6.include?(ip) && NOT_PUBLIC_V6.none? { |range| range.include?(ip) }
  rescue IPAddr::Error
    false
  end

  # Counts everything read from the connection. Net::HTTP has no limit on
  # headers, so a hostile server could fill our memory with them.
  module Capped
    attr_writer :bytes_left

    def read_nonblock(...)
      got = super
      if got.is_a?(String)
        @bytes_left -= got.bytesize
        raise Unreachable if @bytes_left.negative?
      end
      got
    end
  end

  class Connection < Net::HTTP
    attr_accessor :max_bytes

    private

    def connect
      super
      @socket.io.extend(Capped)
      @socket.io.bytes_left = max_bytes
    end
  end

  def initialize(seconds: SECONDS, requests: REQUESTS)
    @ends = now + seconds
    @requests = requests
  end

  # `types` are the content types to accept, as prefixes.
  def get(address, types:, max_bytes:)
    uri = parse(address)
    REDIRECTS.succ.times do
      response = request(uri, max_bytes, types)
      return reply(uri, response) unless response.is_a?(Net::HTTPRedirection) && response["location"]

      uri = parse(join(uri, response["location"]))
    end
    raise Unreachable
  end

  private

  def parse(address)
    uri = URI.parse(Addressable::URI.parse(address.to_s.strip).normalize.to_s)
    ok = uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? && uri.port == uri.default_port
    ok ? uri : raise(Unreachable)
  rescue URI::Error, Addressable::URI::InvalidURIError, ArgumentError, EncodingError
    raise Unreachable
  end

  def join(uri, location)
    Addressable::URI.join(uri.to_s, location.to_s.scrub).to_s
  rescue Addressable::URI::InvalidURIError, ArgumentError, EncodingError
    raise Unreachable
  end

  def request(uri, max_bytes, types)
    raise Unreachable if (@requests -= 1).negative?

    # The limits on each read below can be stretched by a server that sends one
    # byte at a time. This one can't.
    Timeout.timeout(time_left) do
      connection = connection_to(uri, max_bytes)
      ask = Net::HTTP::Get.new(uri, "User-Agent" => AGENT, "Accept" => "#{types.join(", ")}, */*;q=0.1", "Accept-Encoding" => "identity")
      connection.start { |http| http.request(ask) { |response| read(response, max_bytes, types) } }
    end
  rescue Unreachable
    raise
  rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, ArgumentError, Zlib::Error
    raise Unreachable
  end

  # Raising before the body is read is what stops a wrong one early. Left alone,
  # Net::HTTP reads it when this returns.
  def read(response, max_bytes, types)
    wanted = response.is_a?(Net::HTTPSuccess) && types.any? { |type| response.content_type.to_s.start_with?(type) }
    raise Unreachable unless wanted || response.is_a?(Net::HTTPRedirection)
    # Asked for as it is. Unpacking what came anyway could make it far larger.
    raise Unreachable if wanted && !["", "identity"].include?(response["content-encoding"].to_s.downcase)

    response.read_body
  end

  def connection_to(uri, max_bytes)
    # The nil means no proxy, whatever the environment says.
    Connection.new(uri.hostname, uri.port, nil).tap do |http|
      http.ipaddr = checked_address(uri.hostname)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = http.ssl_timeout = http.read_timeout = http.write_timeout = [time_left, 6].min
      http.max_retries = 0
      http.max_bytes = max_bytes + HEADER_BYTES
    end
  end

  def checked_address(host)
    addresses = lookup(host)
    raise Unreachable if addresses.empty? || !addresses.all? { |address| self.class.public_address?(address) }

    addresses.min_by { |address| address.include?(":") ? 1 : 0 }
  end

  # The system's own lookup, which also turns forms like 0x7f.1 and 2130706433
  # into the address they mean.
  def lookup(host) = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq

  def reply(uri, response)
    raise Unreachable unless response.is_a?(Net::HTTPSuccess)

    Reply.new(url: uri.to_s, type: response.content_type.to_s.downcase, body: response.body.to_s)
  end

  def time_left = (@ends - now).then { |left| left.positive? ? left : raise(Unreachable) }

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
