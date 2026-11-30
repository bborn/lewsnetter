# frozen_string_literal: true

require "active_job"

module LewsnetterRails
  # ActiveJob that pushes one or many subscribers to Lewsnetter. Used by
  # the acts_as_subscriber after_commit hook (single) and Backfill.run
  # (batched). Keeps retries near the data so a deploy-time blip can't
  # silently drop a sync.
  class SyncJob < ActiveJob::Base
    queue_as { LewsnetterRails.configuration.job_queue }

    retry_on LewsnetterRails::TransportError, wait: :polynomially_longer, attempts: 5
    retry_on Faraday::Error, wait: :polynomially_longer, attempts: 5

    # Only registered if the host app actually has ActiveRecord loaded
    # (the gem itself doesn't depend on AR — works fine in non-AR Rack apps).
    discard_on ActiveRecord::RecordNotFound if defined?(ActiveRecord)

    # Sync a single record. `model_class` + `id` so the job arg is small
    # and we re-fetch fresh state on perform (the user may have edited
    # again between enqueue + run).
    def perform(model_class:, id:, mapper:)
      return unless LewsnetterRails.configuration.enabled
      record = model_class.constantize.find(id)
      payload = mapper.constantize.call(record)
      return if payload.nil?

      summary = LewsnetterRails::Client.new.upsert(payload)

      if summary.is_a?(Hash) && summary["errors"].is_a?(Array)
        raise LewsnetterRails::Error, "Lewsnetter rejected the subscriber sync" unless summary["errors"].empty?

        counts = summary.values_at("processed", "created", "updated")
        return summary if counts == [1, 1, 0] || counts == [1, 0, 1]
      end

      raise LewsnetterRails::Error, "Lewsnetter returned an invalid subscriber sync summary"
    end
  end
end
