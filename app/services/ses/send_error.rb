module Ses
  # Sorts an error from SES's SendEmail by one question: could the email have
  # gone out anyway? SES has no way to recognise a repeated send, so an email
  # is only ever sent again after an answer that proves it wasn't sent.
  #
  #   :wait     Not sent, and likely to work soon: too fast, or no connection.
  #   :stop     Not sent, and nothing else will be until someone fixes it:
  #             daily limit used up, sending paused, bad keys.
  #   :refused  Not sent: SES refused this one email.
  #   :unknown  It may have gone out: SES didn't answer, or answered 500.
  class SendError
    THROTTLED = /TooManyRequests|Throttl|RequestLimitExceeded|SlowDown/i
    STOPPED = /LimitExceeded|SendingPaused|AccountSuspended|MailFromDomainNotVerified|NotFound|AccessDenied|
      UnrecognizedClient|InvalidClientToken|InvalidSignature|SignatureDoesNotMatch|ExpiredToken|IncompleteSignature|
      MissingAuthentication|OptInRequired|InvalidAccessKey/xi
    # Raised while connecting, before any of the email has left.
    NOT_CONNECTED = [Net::OpenTimeout, SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH,
      Errno::ENETUNREACH, Errno::EADDRNOTAVAIL].freeze

    attr_reader :kind

    # `from`: the address the email was sent from.
    def initialize(error, from: nil)
      @error = error
      @from = from
      @kind = find_kind
    end

    # A new AWS account may only mail addresses it has verified.
    def recipient_not_verified? = kind == :refused && not_verified?

    def not_sent? = kind != :unknown

    # Nobody after this email would get theirs either.
    def account_wide? = %i[wait stop].include?(kind)

    # Amazon turned the AWS account itself away, whoever sends through it. A
    # wrong key or an unverified sender is one team's own.
    def holds_account? = kind == :wait || (kind == :stop && (daily_limit? || code.match?(/SendingPaused|AccountSuspended/i)))

    # The account has sent all it may in 24 hours.
    def daily_limit?
      service_error? && (code.match?(/\ALimitExceeded/i) || @error.message.match?(/daily|24.hour/i))
    end

    def too_fast? = kind == :wait && service_error?

    # Amazon answered, whatever it said.
    def service_error? = @error.is_a?(Aws::Errors::ServiceError)

    # What to tell the person whose send stopped.
    def reason
      return "Amazon SES couldn't be reached." if kind == :wait && !service_error?
      return "Amazon SES said we're sending too fast for this account." if kind == :wait
      return "This AWS account has used up its daily sending limit." if daily_limit?

      case code
      when /SendingPaused/i then "Sending is paused for this AWS account. The Amazon SES console says why."
      when /AccountSuspended/i then "Amazon has suspended sending for this AWS account. The Amazon SES console says why."
      else "Amazon SES refused to send: #{@error.message}"
      end
    end

    private

    def find_kind
      # The AWS library checks the email before it connects.
      return :refused if @error.is_a?(ArgumentError)
      return not_connected? ? :wait : :unknown unless service_error?
      return daily_limit? ? :stop : :wait if code.match?(THROTTLED) || status == 429
      return :unknown if status >= 500 || code.match?(/Internal|ServiceUnavailable/i)
      # 408: SES gave up before it had the whole email.
      return :wait if status == 408
      return :stop if code.match?(STOPPED) || [401, 403].include?(status) || sender_not_verified?

      (400..499).cover?(status) ? :refused : :unknown
    end

    def not_verified? = service_error? && @error.message.match?(/not verified/i)

    # The answer names the addresses that aren't verified. A recipient's is
    # about one person. Our own, or none, is about everyone.
    def sender_not_verified?
      return false unless not_verified?
      named = @error.message.downcase[/region [^:]+:(.*)/m, 1].to_s.scan(/[^\s,;<>"]+@[^\s,;<>"]+/).map { it.chomp(".") }
      named.empty? || @from.nil? || named.include?(@from.downcase)
    end

    # The library only fills in `code` for errors it has no class for.
    def code = @error.code.presence || @error.class.name.demodulize

    def status = @error.context&.http_response&.status_code.to_i

    def not_connected?
      cause = @error.is_a?(Seahorse::Client::NetworkingError) ? @error.original_error : @error
      # "SSL_connect": the handshake failed, whichever error that came as.
      NOT_CONNECTED.any? { |type| cause.is_a?(type) } || cause.message.include?("SSL_connect")
    end
  end
end
