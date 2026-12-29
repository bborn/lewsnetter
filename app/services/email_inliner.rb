# frozen_string_literal: true

# Premailer, with the stylesheets it downloads kept for later emails. MJML links
# each web font's CSS, its default Ubuntu included, and Premailer copies those
# rules into the email. Without this it downloads them again for every recipient.
class EmailInliner < Premailer
  KEEP_FOR = 1.hour
  RETRY_AFTER = 1.minute
  TIMEOUT = 3 # seconds, for the whole download
  MAX_BYTES = 10.megabytes

  @kept = {}
  @lock = Mutex.new

  class << self
    # The stylesheet, or what the block downloads. A failed one is blank, and the
    # email goes out without it, as it always has. A server that hangs is left
    # alone for a while whatever is asked of it, because each try costs TIMEOUT.
    def stylesheet(uri, integrity)
      key = [uri.to_s, integrity]
      [key, uri.site].each { |k| (found = kept(k)) and return found.first }

      css = Timeout.timeout(TIMEOUT) { yield }
      keep(key, css, css.present? ? KEEP_FOR : RETRY_AFTER)
    rescue Timeout::Error
      keep(uri.site, nil, RETRY_AFTER)
    end

    private

    def kept(key)
      @lock.synchronize do
        css, until_time = @kept[key]
        [css] if until_time && until_time > now
      end
    end

    def keep(key, css, time)
      css = css.dup.freeze
      @lock.synchronize do
        @kept.delete(key)
        @kept[key] = [css, now + time]
        # Every entry counts for a little, so failures can't pile up either.
        @kept.shift while @kept.sum { |k, (kept_css, _)| k.to_s.bytesize + kept_css.to_s.bytesize + 1.kilobyte } > MAX_BYTES
      end
      css
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # Goes on the one CSS parser Premailer made for this email. css_parser still
  # does the downloading, so it still refuses internal addresses.
  module KeptStylesheets
    def read_remote_file(uri, integrity: nil)
      # As css_parser does: a stylesheet counts once per email.
      return nil, nil if @loaded_uris.include?(uri.to_s)

      css = EmailInliner.stylesheet(Addressable::URI.parse(uri.to_s), integrity) { super.first }
      @loaded_uris << uri.to_s
      [css&.dup, nil]
    end
  end

  private

  def load_css_from_html!
    @css_parser.extend(KeptStylesheets)
    super
  end
end
