# frozen_string_literal: true

module Ses
  # Campaign and sequence sends always name a configuration set, and SES
  # rejects a send that names one the account doesn't have.
  module ConfigurationSet
    # Returns :exists or :created. SES errors other than "already there" are
    # left to the caller.
    def self.find_or_create(client:, name:)
      client.get_configuration_set(configuration_set_name: name)
      :exists
    rescue Aws::SESV2::Errors::NotFoundException
      begin
        client.create_configuration_set(configuration_set_name: name)
        :created
      rescue Aws::SESV2::Errors::AlreadyExistsException
        :exists
      end
    end
  end
end
