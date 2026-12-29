# Builds an AWS SES v2 (or SNS) client for a given team using that team's
# Team::SesConfiguration. Raises NotConfigured when the team has no SES
# config yet — callers (SesSender, Verifier, SNS webhook) decide whether to
# stub, error out, or surface the failure to the user.
#
# Note: the `encrypted_*` column readers return *decrypted* plaintext at
# read time — Rails 7+ `encrypts` is transparent in Ruby. The column name
# only reminds us that ciphertext is what's on disk.
module Ses
  class ClientFor
    class NotConfigured < StandardError; end

    # For a question a send waits for. The library's own limits add up to minutes.
    QUICK = {http_open_timeout: 3, http_read_timeout: 5, retry_mode: "legacy", retry_limit: 1}.freeze

    # retries: false for sending an email. The AWS library repeats a call that
    # got no answer, and SES would then mail the person twice.
    def self.call(team, retries: true, quick: false)
      config = team.ses_configuration
      raise NotConfigured, "Team #{team.id} has no SES configured" unless config&.configured?

      Aws::SESV2::Client.new(
        access_key_id: config.encrypted_access_key_id,
        secret_access_key: config.encrypted_secret_access_key,
        region: config.region,
        **(quick ? QUICK : {}),
        **(retries ? {} : {retry_mode: "legacy", retry_limit: 0})
      )
    end

    # The number of the AWS account the team's keys belong to. AWS answers this
    # for any valid key, without a permission. Nil when it doesn't.
    def self.account_id_for(team)
      config = team.ses_configuration
      account = Aws::STS::Client.new(
        access_key_id: config.encrypted_access_key_id,
        secret_access_key: config.encrypted_secret_access_key,
        region: config.region,
        **QUICK
      ).get_caller_identity.account
      account if account.to_s.match?(/\A\d{12}\z/)
    rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError, ArgumentError => e
      Rails.logger.warn("[Ses::ClientFor] team=#{team.id}: couldn't read the AWS account number: #{e.class}: #{e.message}")
      nil
    end

    def self.sns_client_for(team)
      config = team.ses_configuration
      raise NotConfigured, "Team #{team.id} has no SES configured" unless config&.configured?

      Aws::SNS::Client.new(
        access_key_id: config.encrypted_access_key_id,
        secret_access_key: config.encrypted_secret_access_key,
        region: config.region
      )
    end
  end
end
