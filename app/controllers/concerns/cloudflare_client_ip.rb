# frozen_string_literal: true

require "ipaddr"

# Real client IP for rate limiting.
#
# Production is Cloudflare -> kamal-proxy -> Puma. Rails' `request.remote_ip`
# skips private proxy hops and returns the first public address, which for
# traffic through Cloudflare is a Cloudflare edge IP, shared by thousands of
# clients. Keying a limit on it would throttle everyone together.
#
# CF-Connecting-IP carries the real client, but any caller can send that
# header. It is only honoured when the connection really came from a
# Cloudflare edge address (the published ranges below); otherwise the header
# is ignored and `request.remote_ip` is used, so a direct request cannot pick
# its own rate-limit bucket.
module CloudflareClientIp
  extend ActiveSupport::Concern

  # https://www.cloudflare.com/ips-v4 and /ips-v6
  CLOUDFLARE_RANGES = %w[
    173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22
    141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20
    197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13
    104.24.0.0/14 172.64.0.0/13 131.0.72.0/22
    2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32
    2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32
  ].map { |cidr| IPAddr.new(cidr) }.freeze

  private

  # Bucket key for the caller. IPv6 addresses are collapsed to their /64,
  # since one subscriber typically controls the whole prefix.
  def client_ip_bucket
    ip = IPAddr.new(client_ip)
    (ip.ipv6? && !ip.ipv4_mapped?) ? "#{ip.mask(64)}/64" : ip.to_s
  rescue IPAddr::Error
    request.remote_ip.to_s
  end

  def client_ip
    peer = request.remote_ip
    forwarded = request.headers["CF-Connecting-IP"].to_s.strip
    return peer if forwarded.empty? || !cloudflare_address?(peer)

    IPAddr.new(forwarded)
    forwarded
  rescue IPAddr::Error
    peer
  end

  def cloudflare_address?(ip)
    addr = IPAddr.new(ip)
    CLOUDFLARE_RANGES.any? { |range| range.include?(addr) }
  rescue IPAddr::Error
    false
  end
end
