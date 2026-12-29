# Renders a parsed Liquid template with a ceiling on the work it can do.
# Customers write the templates and subscribers fill in the values, and one
# render runs per recipient, so a loop over a huge number must not hold up a
# worker.
#
# Liquid's own score counts the tags it renders. It doesn't count empty loops,
# the length of a range, or what a filter builds, so the context below does.
module LimitedLiquid
  TooMuchWork = Class.new(StandardError)
  MESSAGE = "The merge tags do too much work, such as a loop over a very long range."

  MAX_STEPS = 100_000
  MAX_VALUE_BYTES = 200_000
  MAX_ASSIGNED_BYTES = 1_000_000
  MAX_OUTPUT_BYTES = 5_000_000
  MAX_NUMBER_BITS = 10_000
  MAX_SECONDS = 5

  # Raises TooMuchWork instead of returning Liquid's error text, which would
  # otherwise go out as the whole email.
  def self.render(template, variables = {}, **options)
    limits = template.resource_limits
    limits.render_score_limit = MAX_STEPS
    limits.assign_score_limit = MAX_ASSIGNED_BYTES
    limits.render_length_limit = MAX_OUTPUT_BYTES

    output = template.render(Context.new([variables], {}, {}, false, limits), options)
    raise TooMuchWork, MESSAGE if limits.reached?
    output
  end

  class Context < Liquid::Context
    def initialize(...)
      super
      @deadline = now + MAX_SECONDS
    end

    def evaluate(object)
      super.tap do |value|
        count(value.size) if value.is_a?(Range) || value.is_a?(Array) || value.is_a?(Hash)
      end
    end

    def invoke(method, input = nil, *args)
      check_time
      stop if built_size(method, input, args) > MAX_VALUE_BYTES
      super.tap { |value| stop if too_big?(value) }
    end

    private

    def count(steps)
      check_time
      resource_limits.increment_render_score(steps)
    end

    def check_time
      stop if now > @deadline
    end

    def stop = resource_limits.raise_limits_reached

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # `replace` and `join` can multiply two sizes in one step, so theirs is
    # worked out before they run.
    def built_size(method, input, args)
      case method.to_s
      when "replace"
        text, find, with = input.to_s, args[0].to_s, args[1].to_s
        return 0 if text.bytesize * with.bytesize <= MAX_VALUE_BYTES
        (find.empty? ? text.size + 1 : text.scan(find).size) * with.bytesize
      when "join"
        (input.respond_to?(:size) && !input.is_a?(String)) ? input.size.to_i * args[0].to_s.bytesize : 0
      else 0
      end
    end

    def too_big?(value)
      case value
      when String then value.bytesize > MAX_VALUE_BYTES
      when Integer then value.bit_length > MAX_NUMBER_BITS
      when BigDecimal then value.precision > MAX_NUMBER_BITS / 3
      else false
      end
    end
  end
end
