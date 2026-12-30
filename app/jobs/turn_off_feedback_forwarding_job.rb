class TurnOffFeedbackForwardingJob < ApplicationJob
  queue_as :default
  # SES takes about one such request a second. What was done stays done.
  retry_on Aws::SESV2::Errors::TooManyRequestsException, Seahorse::Client::NetworkingError, wait: 1.minute, attempts: 5 do |job, error|
    Rails.logger.warn("[Ses::FeedbackForwarding] team=#{job.arguments.first.id} gave up: #{error.class}")
  end

  def perform(team)
    Ses::FeedbackForwarding.new(team).turn_off
  end
end
