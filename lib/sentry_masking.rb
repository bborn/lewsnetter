# frozen_string_literal: true

# Masks signed addresses in what Sentry is about to be sent, like
# config/initializers/filter_parameter_logging.rb does for the log, and leaves
# out form fields, queries of our own addresses, values in SQL and the text in a
# failed job's arguments. Called from before_send and before_send_transaction in config/initializers/sentry.rb.
#
# A part that can't be masked is left out. The rest of the event still goes.
module SentryMasking
  MASK = SignedAddresses::MASK
  # A storage link has its signature in the query. The whole link can itself be
  # percent-encoded inside another address.
  STORAGE_PARAMETER = /(X-Amz-(?:Signature|Credential)(?:=|%3D))(?:(?!%26)[^&\s"'#<>])+/i
  STORAGE_NAME = /\AX-Amz-(Signature|Credential)\z/i
  # Anthropic's keys, wherever one turns up.
  AI_KEY = /sk-ant-[\w-]+/
  SQL_VALUE = /'(?:[^']|'')*'/
  RECORD = %r{\Agid://[\w-]+/[\w:]+/\d+\z}
  MAX_DEPTH = 12

  EVENT_PARTS = %i[message transaction transaction_info contexts tags extra user fingerprint dynamic_sampling_context].freeze
  REQUEST_PARTS = %i[url query_string headers env data cookies].freeze

  class << self
    def mask(event)
      whole(event, :contexts) { |contexts| event.contexts = filter_request(contexts) }
      whole(event, :extra) { |extra| event.extra = extra.to_h { |name, value| [name, (name.to_s == "arguments") ? without_text(value) : value] } }
      parts(event, *EVENT_PARTS)
      whole(event, :request) do |request|
        whole(request, :headers) { |headers| request.headers = headers.to_h { |name, value| [name, (name == "Referer") ? without_query(value) : value] } }
        parts(request, *REQUEST_PARTS)
      end
      whole(event, :breadcrumbs) { |buffer| event.breadcrumbs = breadcrumbs(buffer) }
      whole(event, :exception) { |exception| exception.values.each { |one| parts(one, :value) } } if event.respond_to?(:exception)
      # Sentry counts the spans, so there has to be a list.
      whole(event, :spans, instead: []) { |spans| event.spans = clean(spans.map { without_fields(it) }) } if event.respond_to?(:spans)
      event
    end

    def clean(value, depth = 0)
      return MASK if depth > MAX_DEPTH

      case value
      when nil, true, false, Numeric then value
      when Symbol then clean(value.name, depth).then { |text| (text == value.name) ? value : text }
      when Hash then value.to_h { |key, item| [clean(key, depth + 1), secret?(key) ? MASK : clean(item, depth + 1)] }
      when Array then value.map { |item| clean(item, depth + 1) }
      # Anything else is sent as its text, a URI for example.
      else text(value.to_s)
      end
    rescue
      MASK
    end

    private

    # The second layer for ApplicationController#set_sentry_context. What a
    # browser sends to a channel is left out: the transaction names the action.
    def filter_request(contexts)
      contexts.reject { |name, _| name.to_s == "action_cable" }.to_h do |name, context|
        next [name, context] unless name.to_s == "request"

        filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
        [name, filter.filter(context).to_h { |key, value| [key, (key.to_s == "url") ? without_query(value) : value] }]
      end
    end

    def without_query(address) = address.to_s.split("?").first

    # The arguments of a failed job: numbers and records say which one it was.
    def without_text(value, depth = 0)
      return MASK if depth > MAX_DEPTH

      case value
      when nil, true, false, Numeric then value
      when Hash then value.to_h { |key, item| [key.is_a?(Symbol) ? key : MASK, without_text(item, depth + 1)] }
      when Array then value.map { |item| without_text(item, depth + 1) }
      when RECORD then value
      else MASK
      end
    end

    # Rails notes the parameters and the SQL of a request as it goes.
    def without_fields(span)
      description = span[:description]
      description = description.gsub(SQL_VALUE, "?") if span[:op].to_s.start_with?("db")
      span.merge(description: description, data: fields_out(span[:data] || {}))
    end

    def fields_out(data)
      data.reject { |name, _| name.to_s == "params" }.to_h do |name, value|
        case name.to_s
        when "path", "location" then [name, without_query(value)]
        when "sql" then [name, value.to_s.gsub(SQL_VALUE, "?")]
        else [name, value]
        end
      end
    end

    def text(value)
      value.scrub.gsub(AI_KEY, MASK).gsub(SignedAddresses::SIGNED, MASK).gsub(STORAGE_PARAMETER) { "#{$1}#{MASK}" }
    end

    def secret?(key) = key.to_s.match?(STORAGE_NAME)

    def parts(object, *names)
      names.each { |name| whole(object, name) { |value| object.public_send(:"#{name}=", clean(value)) } }
    end

    def whole(object, name, instead: nil)
      value = object.public_send(name)
      yield value unless value.nil?
    rescue
      object.instance_variable_set(:"@#{name}", instead)
    end

    # A copy: a request that is still running adds to the original.
    def breadcrumbs(buffer)
      buffer.dup.tap do |copy|
        copy.buffer = buffer.members.map do |crumb|
          crumb.dup.tap do |masked|
            whole(masked, :data) { |data| masked.data = fields_out(data) }
            parts(masked, :category, :message, :data)
          end
        end
      end
    end
  end
end
