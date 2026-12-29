require "resolv"
require "socket"

module Signups
  # Can a domain receive mail? False only when the DNS clearly says it can't.
  # When the DNS doesn't answer, the email is sent and Amazon finds out.
  module MailDomain
    TIMEOUT = 2

    class << self
      def receives_mail?(domain)
        mail_servers = mail_servers_of(domain)
        # A single "." says "no mail here" (RFC 7505).
        return mail_servers != ["."] if mail_servers.any?
        address?(domain)
      end

      private

      def mail_servers_of(domain)
        Resolv::DNS.open do |dns|
          dns.timeouts = TIMEOUT
          dns.getresources("#{domain}.", Resolv::DNS::Resource::IN::MX).map { |server| server.exchange.to_s.presence || "." }
        end
      rescue Resolv::ResolvError, SystemCallError, IOError
        []
      end

      # Mail goes to the domain's own address when it names no mail server.
      def address?(domain)
        Addrinfo.getaddrinfo("#{domain}.", nil, nil, :STREAM, timeout: TIMEOUT).any?
      rescue Socket::ResolutionError => e
        ![Socket::EAI_NONAME, (Socket::EAI_NODATA if Socket.const_defined?(:EAI_NODATA))].include?(e.error_code)
      rescue SystemCallError, IOError
        true
      end
    end
  end
end
