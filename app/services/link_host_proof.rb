require "resolv"

# A team shows that a link host is theirs with a DNS record that only someone
# who manages the domain can add. Its name is next to the host, because the
# host has a CNAME and DNS allows nothing beside one.
module LinkHostProof
  # Seconds for the whole lookup, however many name servers don't answer.
  LIMIT = 5
  TRIES = [1.5, 3].freeze
  LONGEST_LABEL = 63
  LONGEST_NAME = 253

  # What the page says after a check that didn't find it.
  MESSAGES = %w[missing other no_answer].freeze

  # `status` is "found", "missing", "other" (the record has another value,
  # `value`) or "no_answer".
  Result = Data.define(:status, :value) do
    def initialize(status:, value: nil) = super
  end

  class << self
    def record_name(host) = "_link-host.#{host}"

    # The same each time for one team and one host, and nobody can guess it.
    def record_value(team, host)
      key = Rails.application.key_generator.generate_key("link host proof")
      "team-#{OpenSSL::HMAC.hexdigest("SHA256", key, "#{team.id}:#{host}").first(32)}"
    end

    def check(team, host)
      name = record_name(host)
      return Result.new(status: "missing") unless possible?(name)

      values = Timeout.timeout(LIMIT) { texts(name) }
      return Result.new(status: "found") if values.include?(record_value(team, host))

      # Usually a mistake in copying, next to records that aren't ours.
      other = values.find { it.start_with?("team-") } || values.first
      other ? Result.new(status: "other", value: other.truncate(100)) : Result.new(status: "missing")
    rescue => e
      Rails.logger.info("[link host] DNS didn't answer: #{e.class}")
      Result.new(status: "no_answer")
    end

    private

    # Resolv would ask for "a..b" as "a.b".
    def possible?(name)
      name.length <= LONGEST_NAME && name.split(".", -1).all? { it.length.between?(1, LONGEST_LABEL) }
    end

    # The dot at the end keeps Resolv from trying the server's own domains too.
    def texts(name)
      Resolv::DNS.open(Resolv::DNS::Config.default_config_hash.merge(raise_timeout_errors: true)) do |dns|
        dns.timeouts = TRIES
        dns.getresources("#{name}.", Resolv::DNS::Resource::IN::TXT).map { plain(it.strings.join) }.compact_blank
      end
    end

    def plain(text) = text.dup.force_encoding("UTF-8").scrub.gsub(/\A[\s"]+|[\s"]+\z/, "")
  end
end
