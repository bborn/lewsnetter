# frozen_string_literal: true

# Premailer, with the stylesheets it downloads kept for later emails. MJML links
# each web font's CSS, its default Ubuntu included, and Premailer copies those
# rules into the email. Without this it downloads them again for every recipient.
class EmailInliner < Premailer
  # For one email. MJML's own fonts come to five.
  MAX_STYLESHEETS = 20
  MAX_SECONDS = 5
  # For one download.
  TIMEOUT = 3

  # The kept stylesheets of this process, the least used dropped first.
  class Stylesheets
    KEEP_FOR = 1.hour
    RETRY_AFTER = 1.minute
    MAX_ENTRIES = 300
    MAX_BYTES = 10.megabytes
    MAX_BYTES_EACH = 500.kilobytes

    def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, max_bytes: MAX_BYTES)
      @clock = clock
      @max_bytes = max_bytes
      @lock = Mutex.new
      @kept = {}
      @bytes = 0
    end

    # [css], [nil] for one that failed, or nil when it has to be downloaded.
    def find(key)
      @lock.synchronize do
        entry = @kept[key] or next
        next drop(key) if entry[:until] <= @clock.call

        @kept[key] = @kept.delete(key) # used last, so dropped last
        [entry[:css]]
      end
    end

    # The address counts too: it can be as long as a stylesheet.
    def keep(key, css)
      size = key.sum { |part| part.to_s.bytesize } + css.to_s.bytesize
      return if size > MAX_BYTES_EACH

      entry = {css: css.dup.freeze, size: size, until: @clock.call + (css.present? ? KEEP_FOR : RETRY_AFTER)}
      @lock.synchronize do
        drop(key)
        @kept[key] = entry
        @bytes += size
        drop(@kept.first.first) while @kept.size > MAX_ENTRIES || @bytes > @max_bytes
      end
    end

    private

    def drop(key)
      entry = @kept.delete(key)
      @bytes -= entry[:size] if entry
      nil
    end
  end

  class << self
    attr_accessor :stylesheets
  end
  self.stylesheets = Stylesheets.new

  # Goes on the one CSS parser Premailer made for this email. css_parser still
  # does the downloading, so it still refuses internal addresses. A stylesheet
  # that can't be had is left out of the email, as it always was.
  module KeptStylesheets
    def read_remote_file(uri, integrity: nil)
      return nil, nil unless CssParser::Parser::REMOTE_ALLOWED_SCHEMES.include?(uri.scheme)
      # As css_parser does: a stylesheet counts once per email.
      return nil, nil if @loaded_uris.include?(uri.to_s) || @loaded_uris.size >= MAX_STYLESHEETS

      key = [uri.to_s, integrity]
      css, = EmailInliner.stylesheets.find(key) || [download(key) { super.first }]
      @loaded_uris |= [uri.to_s]
      [css&.dup, nil]
    end

    private

    def download(key)
      left = MAX_SECONDS - (@seconds_downloading ||= 0)
      return if left <= 0

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        # So that css_parser says why, instead of only returning nothing.
        @options[:io_exceptions] = true
        css = Timeout.timeout([TIMEOUT, left].min) { yield }
      rescue Timeout::Error
        # Cut short by this email's own limit, it may be fine for the next one.
        return if left < TIMEOUT
      rescue CssParser::RemoteFileError => e
        return if e.cause.is_a?(SsrfFilter::PrivateIPAddress) || e.cause.is_a?(SsrfFilter::InvalidUriScheme)
      ensure
        @options[:io_exceptions] = false
        @seconds_downloading += Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end
      EmailInliner.stylesheets.keep(key, css)
      css
    end
  end

  private

  def load_css_from_html!
    @css_parser.extend(KeptStylesheets)
    super
  end
end
