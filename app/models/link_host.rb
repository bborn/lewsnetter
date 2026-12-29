# A host that a team's email links use or have used: its own link host, or a
# name under CUSTOMER_DOMAIN. Rows are only added, never changed or removed, so
# links in sent emails keep opening and a name never goes to another team.
# AllowedHosts asks this list who may use a host.
#
# A host belongs to one team, the first that has it here. A `duplicate` is from
# before that rule: its team's old links keep opening, but the host is another's.
class LinkHost < ApplicationRecord
  # Nil once the team is deleted.
  belongs_to :team, optional: true

  normalizes :host, with: ->(host) { AllowedHosts.plain(host) }
  validates :host, presence: true

  # Names that look like they are the install's own.
  RESERVED = %w[mail bounce www app api abuse postmaster dmarc billing support admin security help status].freeze
  # For a name that is reserved, or has no Latin letters to make a name from.
  FALLBACK = "sender"
  MAX_LENGTH = 40
  # Letters of other alphabets that look like Latin ones.
  LOOKALIKES = "аеорсухіјѕһԁкмтвнαορνικτυεχ"
  LATIN = "aeopcyxijshdkmtbhaopviktuex"

  class << self
    # Puts a team's own host in the list. False when it is another team's. Two
    # teams can save one at the same moment: the unique index lets one through.
    # A deleted team's host goes to the team that has `proven` it is theirs. The
    # old row stays as a duplicate, for the links in that team's emails.
    def remember(team_id, host, proven: false)
      return true if exists?(team_id: team_id, host: host)
      return false if taken?(team_id, host, proven: proven)

      transaction(requires_new: true) do
        where(host: host, team_id: nil).update_all(duplicate: true) if proven
        create!(team_id: team_id, host: host)
      end
      true
    rescue ActiveRecord::RecordNotUnique
      exists?(team_id: team_id, host: host)
    end

    # In the list, and not as this team's. A deleted team's host stays taken
    # until someone proves it is theirs.
    def taken?(team_id, host, proven: false)
      teams = where(host: host).pluck(:team_id)
      teams.compact! if proven
      !teams.empty? && teams.compact.exclude?(team_id)
    end

    # The team's name under the domain, made the first time it is needed. It
    # stays the same when the team is renamed. Two jobs can ask at the same
    # moment, for one team or for two that want the same name: the unique
    # indexes let one through, and the other looks again.
    def customer_host(team, domain)
      name = name_for(team.name)
      (1..).each do |number|
        made = find_by(team_id: team.id, customer_domain: domain)
        return made.host if made

        host = "#{name}#{"-#{number}" if number > 1}.#{domain}"
        next if exists?(host: host)

        begin
          transaction(requires_new: true) { create!(team_id: team.id, host: host, customer_domain: domain) }
        rescue ActiveRecord::RecordNotUnique
          next
        end
        return host
      end
    end

    def name_for(team_name)
      name = team_name.to_s.scrub("").unicode_normalize(:nfkc).downcase.tr(LOOKALIKES, LATIN)
      return FALLBACK if name.match?(/[\p{L}&&[^\p{Latin}]]/)

      name = I18n.transliterate(name.delete("'’"), locale: :en, replacement: "").downcase
        .gsub(/[^a-z0-9]+/, "-").delete_prefix("-").first(MAX_LENGTH).delete_suffix("-")
      (name.empty? || reserved?(name)) ? FALLBACK : name
    end

    private

    def reserved?(name)
      reserved = (RESERVED + AllowedHosts.reserved_names).map { shape(it) }
      [name, name.sub(/[\d-]+\z/, "")].any? { reserved.include?(shape(it)) }
    end

    # What a name looks like at a glance: "Supp0rt" and "sup-port" are support.
    def shape(name) = name.downcase.delete("-").gsub("rn", "m").gsub("vv", "w").tr("0i15", "olls")
  end
end
