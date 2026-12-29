require "test_helper"

class Ses::SendErrorTest < ActiveSupport::TestCase
  def service_error(code, message: "no", status: 400)
    context = Seahorse::Client::RequestContext.new
    context.http_response.status_code = status
    Aws::SESV2::Errors.const_get(code).new(context, message)
  end

  def network_error(error) = Seahorse::Client::NetworkingError.new(error)

  def kind(error) = Ses::SendError.new(error).kind

  test "only an answer or a failed connection proves the email wasn't sent" do
    {
      wait: [
        service_error("TooManyRequestsException", status: 429, message: "Maximum sending rate exceeded."),
        service_error("ThrottlingException", message: "Rate exceeded"),
        service_error("ThrottlingException", message: "Rate exceeded", status: 503),
        network_error(Net::OpenTimeout.new), network_error(SocketError.new("getaddrinfo")),
        network_error(Errno::ECONNREFUSED.new), Errno::EHOSTUNREACH.new,
        network_error(OpenSSL::SSL::SSLError.new("SSL_connect returned=1 errno=0")),
        network_error(Errno::ECONNRESET.new("SSL_connect")),
        service_error("SomethingNew", status: 429), service_error("SomethingNew", status: 408)
      ],
      stop: [
        service_error("TooManyRequestsException", status: 429, message: "Daily message quota exceeded."),
        service_error("LimitExceededException"), service_error("SendingPausedException"),
        service_error("AccountSuspendedException"), service_error("MailFromDomainNotVerifiedException"),
        service_error("NotFoundException", status: 404), service_error("UnrecognizedClientException", status: 403),
        service_error("SomethingNew", status: 403),
        service_error("MessageRejected", message: "Email address is not verified.")
      ],
      refused: [
        service_error("MessageRejected", message: "Message contains a virus"),
        service_error("BadRequestException", message: "Local address contains control characters"),
        ArgumentError.new("missing required parameter")
      ],
      unknown: [
        network_error(Net::ReadTimeout.new), network_error(EOFError.new), network_error(Errno::ECONNRESET.new),
        network_error(OpenSSL::SSL::SSLError.new("SSL_read: unexpected eof")),
        service_error("InternalServiceErrorException", status: 500), service_error("InternalFailure", status: 500),
        service_error("SomethingNew", status: 200), StandardError.new("?")
      ]
    }.each do |expected, errors|
      errors.each { |error| assert_equal expected, kind(error), "#{error.class}: #{error.message}" }
    end
  end

  test "not verified stops the send only when it's about the sender" do
    error = service_error("MessageRejected", message: "Email address is not verified. The following identities " \
      "failed the check in region US-EAST-1: Ann <ann@example.com>, bob@example.com.")
    {"news@example.com" => :refused, "Bob@example.com" => :stop, "ann@example.com" => :stop, nil => :stop}.each do |from, expected|
      assert_equal expected, Ses::SendError.new(error, from: from).kind, from.inspect
    end
  end

  test "the reason is in plain words" do
    reason = ->(error) { Ses::SendError.new(error).reason }
    assert_equal "Amazon SES couldn't be reached.", reason.call(network_error(Net::OpenTimeout.new))
    assert_equal "Amazon SES said we're sending too fast for this account.", reason.call(service_error("TooManyRequestsException", status: 429))
    assert_equal "This AWS account has used up its daily sending limit.", reason.call(service_error("LimitExceededException"))
    assert_match(/\ASending is paused/, reason.call(service_error("SendingPausedException")))
    assert_equal "Amazon SES refused to send: bad key", reason.call(service_error("UnrecognizedClientException", status: 403, message: "bad key"))
  end
end
