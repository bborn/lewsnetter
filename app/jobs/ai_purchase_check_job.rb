# Runs every hour, for payments whose Stripe event got lost or couldn't be
# handled. Event jobs aren't tried again.
class AIPurchaseCheckJob < ApplicationJob
  queue_as :default

  def perform
    return unless billing_enabled?

    AI::Purchase.to_check.find_each do |purchase|
      purchase.sync
    rescue => error
      # The next hour tries again.
      Rails.logger.error("[ai] purchase #{purchase.id} not checked: #{error.class}: #{error.message}")
      Sentry.capture_exception(error)
    end
  end
end
