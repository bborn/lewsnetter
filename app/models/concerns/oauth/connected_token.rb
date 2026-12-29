# frozen_string_literal: true

module Oauth
  # Gives every access token of one connection (one time a person approved an
  # app, and all its renewals since) the same connection_id, so the whole
  # connection can be ended without touching the person's other ones.
  #
  # Doorkeeper links a renewed token to the one before it only until the new
  # one is first used, so the link can't be followed later.
  module ConnectedToken
    extend ActiveSupport::Concern

    included do
      before_create :join_connection
    end

    def end_connection!
      return if connection_id.blank?

      revoked = self.class.where(connection_id: connection_id, revoked_at: nil).update_all(revoked_at: Time.current)
      return if revoked.zero?

      Rails.logger.warn(
        "[oauth] refresh token reused, connection ended: " \
        "application=#{application_id} connection=#{connection_id} revoked=#{revoked}"
      )
    end

    private

    def join_connection
      self.connection_id ||= renewed_connection_id || SecureRandom.uuid
    end

    # Tokens issued before connection_id existed get theirs here, at their
    # next renewal.
    def renewed_connection_id
      return if previous_refresh_token.blank?

      previous = self.class.where(refresh_token: previous_refresh_token)
      previous.where(connection_id: nil).update_all(connection_id: SecureRandom.uuid)
      previous.pick(:connection_id)
    end
  end
end
