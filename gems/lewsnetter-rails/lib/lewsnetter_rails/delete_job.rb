# frozen_string_literal: true

require "active_job"

module LewsnetterRails
  # ActiveJob behind the acts_as_subscriber destroy hook. Takes the
  # external_id (the source record no longer exists by perform time) and
  # retries transport errors like SyncJob, so a deploy-time blip delays the
  # delete instead of dropping it. A 404 means the subscriber is already
  # gone (e.g. an earlier attempt landed but its response was lost), which
  # is the outcome we wanted.
  class DeleteJob < ActiveJob::Base
    queue_as { LewsnetterRails.configuration.job_queue }

    retry_on LewsnetterRails::TransportError, wait: :polynomially_longer, attempts: 5
    retry_on Faraday::Error, wait: :polynomially_longer, attempts: 5

    def perform(external_id:)
      return unless LewsnetterRails.configuration.enabled
      LewsnetterRails::Client.new.delete(external_id: external_id)
    rescue LewsnetterRails::TransportError => e
      raise unless e.status == 404
      LewsnetterRails.configuration.logger&.info("[LewsnetterRails] delete skipped, #{external_id} already absent")
      nil
    end
  end
end
