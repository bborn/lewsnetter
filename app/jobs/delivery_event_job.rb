# What an SES event says about an email that was still being handed over when
# the event came. By now SesSender has saved SES's answer, or never got one.
# The subscriber was dealt with when the event came (Webhooks::Ses::SnsController).
class DeliveryEventJob < ApplicationJob
  EVENTS = %w[Delivery Bounce Complaint Reject].freeze
  WAIT = Delivery::HANDING_OVER + 30.seconds

  queue_as :default
  retry_on ActiveRecord::StatementTimeout, ActiveRecord::LockWaitTimeout, wait: 1.minute, attempts: 10

  def perform(delivery_id, message_id, event, at:, bounce_type: nil, bounce_subtype: nil, reason: nil)
    delivery = Delivery.find_by(id: delivery_id)
    return if delivery.nil?

    case delivery.confirm_sent!(message_id)
    when :handing_over
      self.class.set(wait: WAIT).perform_later(delivery_id, message_id, event, at:, bounce_type:, bounce_subtype:, reason:)
    when :confirmed
      record(delivery, event, at:, bounce_type:, bounce_subtype:, reason:)
    end
  end

  private

  def record(delivery, event, at:, bounce_type:, bounce_subtype:, reason:)
    case event
    when "Delivery" then delivery.mark_delivered!(at:)
    when "Complaint" then delivery.mark_complained!(at:)
    when "Reject" then delivery.mark_rejected!(reason:)
    when "Bounce"
      return delivery.mark_delivered!(at:) if Delivery.automatic_reply?(bounce_type, bounce_subtype)
      # What came in since then says more.
      return if delivery.complained_at || delivery.bounce_type == "Permanent"
      delivery.mark_bounced!(type: bounce_type, subtype: bounce_subtype, at:)
      if bounce_type == "Transient"
        Suppression.suppress_after_repeated_soft_bounces(team: delivery.campaign.team, subscriber: delivery.subscriber)
      end
    end
  end
end
