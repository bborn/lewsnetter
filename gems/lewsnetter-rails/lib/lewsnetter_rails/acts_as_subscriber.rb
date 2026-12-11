# frozen_string_literal: true

require "active_support/core_ext/class/attribute"
require "active_support/core_ext/module/delegation"

module LewsnetterRails
  # Mixin for the source app's user-like model. Mirrors the intercom-rails
  # pattern: declare which mapper turns a record into a Lewsnetter payload,
  # and after_commit will enqueue a sync job. Destroys enqueue a DeleteJob.
  #
  # Usage in the source app's model:
  #
  #   class User < ApplicationRecord
  #     include LewsnetterRails::ActsAsSubscriber
  #     acts_as_lewsnetter_subscriber mapper: "Lewsnetter::UserMapper"
  #   end
  #
  # And a mapper that converts a User to the Lewsnetter payload shape:
  #
  #   class Lewsnetter::UserMapper
  #     def self.call(user)
  #       {
  #         external_id: user.id.to_s,
  #         email:       user.email,
  #         name:        user.full_name,
  #         subscribed:  !user.email_opt_out?,
  #         attributes: {
  #           tenant_type:        user.tenant_type,        # "brand" | "events" | "influencer"
  #           tabs_enabled:       user.tabs_enabled,       # array — Lewsnetter normalizes CSV too
  #           plan:               user.plan,
  #           subdomain:          user.subdomain,
  #           intercom_signed_up_at: user.created_at,
  #           # ...whatever you want to segment on
  #         }
  #       }
  #     end
  #   end
  module ActsAsSubscriber
    extend ActiveSupport::Concern

    included do
      class_attribute :lewsnetter_mapper, :lewsnetter_only_if, instance_writer: false, instance_predicate: false
      delegate :lewsnetter_mapper=, :lewsnetter_only_if=, to: :class
    end

    class_methods do
      def acts_as_lewsnetter_subscriber(mapper:, only_if: nil)
        self.lewsnetter_mapper = mapper
        self.lewsnetter_only_if = only_if

        after_commit :enqueue_lewsnetter_sync, on: %i[create update]
        after_commit :enqueue_lewsnetter_delete, on: :destroy
      end
    end

    def enqueue_lewsnetter_sync
      return unless LewsnetterRails.configuration.enabled
      return if lewsnetter_only_if && !instance_exec(&lewsnetter_only_if)
      LewsnetterRails::SyncJob.perform_later(
        model_class: self.class.name,
        id: id,
        mapper: lewsnetter_mapper
      )
    end

    # The record is gone once this runs, so capture the external_id now and
    # let DeleteJob retry the call; a network blip can't break the host
    # app's destroy or leave the subscriber behind in Lewsnetter.
    def enqueue_lewsnetter_delete
      return unless LewsnetterRails.configuration.enabled
      LewsnetterRails::DeleteJob.perform_later(external_id: LewsnetterRails.external_id_for(self))
    end
  end
end
