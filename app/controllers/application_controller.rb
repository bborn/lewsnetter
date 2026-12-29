class ApplicationController < ActionController::Base
  include Controllers::Base

  protect_from_forgery with: :exception, prepend: true

  # PaperTrail: stamp every write with `current_user.id` as whodunnit. The
  # `versions` table stores it as a string; the History UI resolves it back
  # via `User.find_by(id: whodunnit)&.email`. Devise hasn't always populated
  # `current_user` by the time non-Account controllers fire (webhooks,
  # tracking pixels, etc.), so we guard with `respond_to?` rather than
  # assuming a signed-in user is present.
  before_action :set_paper_trail_whodunnit

  # Replaces BulletTrain's, which runs before every action. Sentry gets the
  # address, controller, action and user id. lib/sentry_masking.rb masks the
  # signed part of an address.
  def set_sentry_context
    return unless Sentry.initialized?

    Sentry.configure_scope do |scope|
      scope.set_user(id: current_user.id, email: current_user.email) if current_user
      scope.set_context("request", {url: request.base_url + request.path, controller: controller_path, action: action_name})
    end
  end

  def user_for_paper_trail
    return nil unless respond_to?(:current_user)
    current_user&.id&.to_s
  end
end
