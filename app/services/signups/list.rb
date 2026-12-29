module Signups
  # Puts the person behind a sign-up on the team's list. Both ways in call it
  # inside a transaction: the confirmation button, and a form without one.
  module List
    class << self
      # Somebody who is on it already gets the form's tags, and the details they
      # hadn't given before. What the team knows is never replaced, because
      # anybody can type anything beside somebody's address.
      def add(signup, state:, **attributes)
        address = Address.new(signup.team, signup.email)
        address.suppression.destroy! if address.soft_bounces?
        rows = address.subscribers.presence || [signup.team.subscribers.new(email: signup.email)]
        rows.each { |subscriber| welcome(subscriber, signup) }
        signup.update!(state: state, subscriber: rows.first, next_try_at: nil, **attributes)
      end

      # Once they're on the list, so a sequence that can't start, like one whose
      # exit segment fails, never keeps them off it. Its own rules decide who gets
      # it: once each, nobody in its exit segment, and so on.
      def start_sequence(signup)
        signup.signup_form.welcome&.enroll!(signup.subscriber)
      rescue => error
        Sentry.capture_exception(error)
      end

      private

      def welcome(subscriber, signup)
        known = subscriber.custom_attributes || {}
        subscriber.update!(
          subscribed: true,
          unsubscribed_at: nil,
          name: subscriber.name.presence || signup.first_name,
          custom_attributes: known.merge(signup.fields.select { |key, answer| SignupForm::Question.answered?(answer) && !SignupForm::Question.answered?(known[key]) }),
          tags: subscriber.tags | signup.signup_form.tags
        )
      end
    end
  end
end
