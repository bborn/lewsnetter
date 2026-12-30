# frozen_string_literal: true

require "active_support"
require "active_support/core_ext"
require "uri"

# The hosts an install answers on, from the ALLOWED_HOSTS setting. Unset, the
# app answers on any host, as it always has. docs/self-hosting.md describes it.
#
# Set, Rails' own HostAuthorization turns every other host away with a bare
# 404, before any part of the app runs. The hosts of BASE_URL, APP_BASE_URL and
# MARKETING_BASE_URL are always allowed. A customer's host is allowed only for
# what the people it emails open: a team's own link host, or its name under
# CUSTOMER_DOMAIN. LinkHost has the list. Those pages get no cookie and run no
# script (see UseConfiguredAddress), so what a customer makes never meets a sign-in.
#
# This file is required from config/application.rb and kept out of the
# autoloader, because an initializer uses it.
module AllowedHosts
  class InvalidSetting < StandardError; end

  HOST = /[a-z0-9-]+(?:\.[a-z0-9-]+)*/i
  HOST_ONLY = /\A#{HOST}\z/
  ADDRESS = %r{\Ahttps?://#{HOST}(?::\d{1,5})?/?\z}i
  # BASE_URL comes first: its port wins when two of them share a host.
  ADDRESS_SETTINGS = %w[BASE_URL APP_BASE_URL MARKETING_BASE_URL].freeze

  LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  CUSTOMER_DOMAIN = /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]\z/

  HEALTH_CHECK = "/up"
  # People also post to these: the unsubscribe button, a sign-up form, and the
  # button that confirms a sign-up.
  POST_PATHS = ["/unsubscribe/", "/f/", "/confirm/"].freeze
  # And the tracking links, and the images and fonts in emails. An image redirects to the
  # disk path when uploads are kept on the server.
  RECIPIENT_PATHS = [*POST_PATHS, "/track/", "/e/", "/fonts/", "/rails/active_storage/disk/", "/assets/"].freeze
  # No segment may start with a dot, so ".." can't climb out of public/.
  FILE_PATH = %r{\A(?:/[\w@-][\w@.-]*)+\z}

  # Request key for the teams a customer's host belongs to. Not there when a
  # request names only the install's own hosts.
  LINK_HOST_TEAMS = "allowed_hosts.link_host_teams"

  # Fonts and styles are what the unsubscribe page loads, and its button posts
  # to the page's own address.
  CUSTOMER_HOST_HEADERS = {
    "content-security-policy" => "default-src 'none'; style-src 'self' https://rsms.me https://fonts.googleapis.com; " \
      "font-src 'self' https://rsms.me https://fonts.gstatic.com; img-src 'self' data:; " \
      "base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
    "x-content-type-options" => "nosniff",
    # A tracked click tells the shop which site it came from, never the link.
    "referrer-policy" => "strict-origin"
  }.freeze

  # What every other host gets.
  REFUSAL = lambda do |env|
    Rails.logger&.info { "[hosts] 404 for a host not in ALLOWED_HOSTS: #{env["action_dispatch.blocked_hosts"].inspect.first(300)}" }
    body = "Not Found\n"
    headers = {"content-type" => "text/plain", "content-length" => body.bytesize.to_s}
    [404, headers, (env["REQUEST_METHOD"] == "HEAD") ? [] : [body]]
  end

  # Runs right after HostAuthorization. Replaces what the request says about
  # its host with the matching address from the settings, so everything after
  # this, gems included, builds addresses from the settings.
  class UseConfiguredAddress
    def initialize(app)
      @app = app
      @authorities = AllowedHosts.authorities
    end

    def call(env)
      host = env["action_dispatch.authorized_host"].to_s.downcase
      # Not in the list: a customer's host, or anything at all on /up.
      env["HTTP_HOST"] = @authorities[host] || host
      %w[HTTP_X_FORWARDED_HOST HTTP_X_FORWARDED_PORT HTTP_FORWARDED].each { |header| env.delete(header) }
      @authorities.key?(host) ? @app.call(env) : on_customer_host(env)
    end

    private

    def on_customer_host(env)
      env.delete("HTTP_COOKIE")
      status, headers, body = @app.call(env)
      headers = headers.to_h.reject { |name, _| name.downcase == "set-cookie" || CUSTOMER_HOST_HEADERS.key?(name.downcase) }
      [status, headers.merge(CUSTOMER_HOST_HEADERS), body]
    end
  end

  # For Active Storage's own links to files kept on the server. On a customer's
  # host they open only an image of a team that has the host.
  module OnlyOwnImages
    def self.prepended(controller)
      controller.before_action :refuse_other_files, only: :show
    end

    private

    def refuse_other_files
      return unless request.get_header(LINK_HOST_TEAMS)

      key = decode_verified_key&.dig(:key)
      images = EmailImage.joins(file_attachment: :blob).where(active_storage_blobs: {key: key})
      head :not_found if images.none? { AllowedHosts.open_here?(request, it.team_id) }
    end
  end

  class << self
    def on?
      ENV["ALLOWED_HOSTS"].present?
    end

    # The address to publish for this install, like "https://app.example.com".
    # Nil when the setting is off: callers then use the request, as before.
    def origin
      uri("BASE_URL").origin if on?
    end

    # Each allowed host with the port it is served on, if that isn't the usual.
    def authorities
      addresses = ADDRESS_SETTINGS.select { |name| ENV[name].present? }.map { |name| uri(name) }
      port = addresses.first.authority[/:\d+\z/]
      addresses.reverse.to_h { |address| [address.host, address.authority] }
        .reverse_merge(entries.to_h { |host| [host.downcase, "#{host.downcase}#{port}"] })
    end

    # Like "example.net": teams without a link host get a name under it.
    def customer_domain
      ENV["CUSTOMER_DOMAIN"].presence&.downcase
    end

    # Names under it that no team gets, besides LinkHost::RESERVED.
    def reserved_names
      ENV["CUSTOMER_DOMAIN_RESERVED"].to_s.split(",").map { |name| name.strip.downcase }.reject(&:empty?)
    end

    # The one form a link host is saved, checked and listed in. Empty when there
    # are only dots and spaces.
    def plain(host)
      host = host.to_s.strip.downcase
      last = host.rindex(/[^.\s]/)
      last ? host[..last] : ""
    end

    # Why a team can't have this as its own link host, nil when it can.
    def taken_by_install(host)
      host = plain(host)
      if on? && authorities.key?(host)
        "one of the app's own hosts"
      elsif customer_domain && under?(host, customer_domain)
        "under #{customer_domain}, where the app gives out the names"
      end
    end

    # On a customer's host, false for something of a team that never had it. An
    # image outlives its team, and so do the hosts of a deleted team: both are
    # then without one.
    def open_here?(request, team_id)
      teams = request.get_header(LINK_HOST_TEAMS)
      teams.nil? || teams.include?(team_id)
    end

    # Called when the app boots.
    def validate!
      raise InvalidSetting, "CUSTOMER_DOMAIN needs ALLOWED_HOSTS to be set too" if customer_domain && !on?
      return unless on?

      entries.each.with_index(1) do |entry, position|
        next if entry.match?(HOST_ONLY)

        raise InvalidSetting, "ALLOWED_HOSTS must be host names separated by commas, like " \
          "app.example.com,www.example.com, without a scheme, path, port, wildcard or blank entry. " \
          "Entry #{position} isn't one."
      end

      raise InvalidSetting, "ALLOWED_HOSTS needs BASE_URL to be set too" if ENV["BASE_URL"].blank?

      ADDRESS_SETTINGS.each do |name|
        next if ENV[name].blank? || ENV[name].match?(ADDRESS)

        raise InvalidSetting, "#{name} must be an address like https://app.example.com when ALLOWED_HOSTS is set"
      end
      validate_customer_domain! if customer_domain
    end

    def protect(config)
      config.hosts = authorities.keys
      config.host_authorization = {exclude: method(:open_to_other_hosts?), response_app: REFUSAL}
      config.middleware.insert_after ActionDispatch::HostAuthorization, UseConfiguredAddress
      # Rack::Cors goes to the top of the stack and answers preflights itself.
      config.middleware.move_before Rack::Cors, ActionDispatch::HostAuthorization
    end

    private

    def validate_customer_domain!
      unless customer_domain.match?(CUSTOMER_DOMAIN) && customer_domain.length <= 200
        raise InvalidSetting, "CUSTOMER_DOMAIN must be a domain like example.net, without a scheme, path, port or *"
      end
      if authorities.keys.any? { |host| under?(host, customer_domain) || under?(customer_domain, host) }
        raise InvalidSetting, "CUSTOMER_DOMAIN must be a domain of its own. It can't be, contain or be part of a host " \
          "in BASE_URL, APP_BASE_URL, MARKETING_BASE_URL or ALLOWED_HOSTS."
      end
      return if reserved_names.all?(LABEL)

      raise InvalidSetting, "CUSTOMER_DOMAIN_RESERVED must be single names separated by commas, like shop,news"
    end

    def under?(host, domain) = host == domain || host.end_with?(".#{domain}")

    # HostAuthorization asks this only about a request it would refuse, so a
    # request to an allowed host never costs a query.
    def open_to_other_hosts?(request)
      reading = %w[GET HEAD].include?(request.get_header("REQUEST_METHOD"))
      return true if reading && request.path == HEALTH_CHECK
      return false unless recipient_path?(request, reading)

      # The last one is the one the app goes by.
      [request.get_header("HTTP_HOST"), request.host].uniq.all? { |host| allowed_or_link_host?(request, host) }
    end

    def recipient_path?(request, reading)
      path = request.path
      return request.get_header("REQUEST_METHOD") == "POST" && path.start_with?(*POST_PATHS) unless reading

      path.start_with?(*RECIPIENT_PATHS) || (path.match?(FILE_PATH) && File.file?("#{Rails.public_path}#{path}"))
    end

    def allowed_or_link_host?(request, host)
      host = host.to_s.sub(/:\d+\z/, "").downcase
      return false unless host.match?(/\A[a-z0-9.-]+\z/)
      return true if authorities.key?(host)

      host = plain(host)
      return false if host.empty?

      # A host saved by an older release while a deploy runs isn't in the list,
      # but it is still the team's link host. In the list it has its teams, and
      # a setting alone adds no other.
      teams = LinkHost.where(host: host).pluck(:team_id)
      if teams.none?
        in_settings = Team::SesConfiguration.where("RTRIM(LOWER(unsubscribe_host), '.') = ?", host).pluck(:team_id)
        # Listed without a team, it was a deleted team's, and nobody else could
        # have saved it. So the one team that has it lost its row's team.
        teams += in_settings if teams.empty? || in_settings.one?
      end
      request.set_header(LINK_HOST_TEAMS, teams)
      !teams.empty?
    end

    def entries
      ENV["ALLOWED_HOSTS"].split(",", -1).map(&:strip)
    end

    def uri(name)
      URI.parse(ENV[name].downcase)
    end
  end
end
