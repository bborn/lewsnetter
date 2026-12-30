# frozen_string_literal: true

module AI
  # A team's own Anthropic key. Its AI then runs on that key and nothing else
  # (AI::Access): no limit, not counted, and never the app's key when it fails.
  #
  # Nobody sees the key again once it is saved. It isn't an ApplicationRecord,
  # because those can be sent to webhooks and through the API.
  class Key < ActiveRecord::Base
    self.table_name = "ai_keys"

    # Also in ActiveRecordEncryptionKeys::ENCRYPTED_ATTRIBUTES.
    encrypts :api_key

    belongs_to :team

    around_destroy ->(_, delete) { self.class.wiping(&delete) }

    FORMAT = /\Ask-ant-[\w-]{10,300}\z/
    CHECK_TIMEOUT = 15
    # At debug level RubyLLM logs whole answers.
    NO_LOG = Logger.new(nil)
    UNREADABLE = "Your team's saved key can't be read."

    # What stops a key from working until somebody does something about it.
    PROBLEMS = {
      "refused" => "Anthropic doesn't accept your team's key.",
      "no_credit" => "Your team's Anthropic account is out of credit.",
      "spending_limit" => "Your team's Anthropic account reached the spending limit set there.",
      "not_allowed" => "Your team's Anthropic key can't use the AI model this app uses."
    }.freeze

    class << self
      # Checks a key with Anthropic and saves it in place of the team's old one.
      # Returns nil, or why it wasn't saved, in words for the person.
      def save_for(team, value)
        value = value.to_s.strip
        return "Paste your Anthropic API key." if value.empty?
        return "That is an admin key. Make a normal API key and paste that one." if value.start_with?("sk-ant-admin")
        return "That doesn't look like an Anthropic API key. They start with sk-ant-." unless value.match?(FORMAT)

        why = new(team: team, api_key: value).refusal
        return why if why

        store(team, value)
        nil
      end

      # Which of PROBLEMS an error is, or nil.
      def problem(error)
        case error
        when RubyLLM::UnauthorizedError then "refused"
        when RubyLLM::PaymentRequiredError then "no_credit"
        when RubyLLM::ForbiddenError then "not_allowed"
        when RubyLLM::BadRequestError then "spending_limit" if error.provider_message.to_s.match?(/usage limits/i)
        when RubyLLM::Error then "not_allowed" if error.response.respond_to?(:status) && error.response.status == 404
        end
      end

      # SQLite leaves the old bytes of a row in its file when the row is deleted
      # or moved, and every new backup copies them. Adding a row can move other
      # teams' rows. Inside this it wipes them, so a removed key is gone once the
      # backups from before have expired, as the privacy page says.
      def wiping
        connection.execute("PRAGMA secure_delete = ON")
        yield
      ensure
        connection.execute("PRAGMA secure_delete = OFF")
      end

      private

      def store(team, value)
        # A new row, because changing the old one would read its key first, and
        # that fails for one that can't be read.
        transaction do
          Team.lock.where(id: team.id).pick(:id)
          wiping do
            where(team_id: team.id).delete_all
            create!(team: team, api_key: value, saved_at: Time.current)
          end
        end
      end
    end

    # The settings for calls on this key: this key, straight to Anthropic, and
    # nothing of the app's own to fall back on. They belong to one call or one
    # chat, so two teams at the same time can't get each other's.
    def context(&more)
      RubyLLM.context do |c|
        RubyLLM::Provider.providers.each_value { |provider| provider.configuration_options.each { |option| c.public_send(:"#{option}=", nil) } }
        c.anthropic_api_key = api_key
        # Anthropic's own words stay out of our log and error reports.
        c.redact_error_messages = true
        c.logger = NO_LOG
        more&.call(c)
      end
    end

    # Asks Anthropic for one of its models, which is free. Nil when it takes the
    # key.
    def refusal
      settings = context do |c|
        c.request_timeout = CHECK_TIMEOUT
        c.max_retries = 0
      end
      RubyLLM::Providers::Anthropic.new(settings.config).connection.get("v1/models") { |request| request.params = {limit: 1} }
      nil
    rescue RubyLLM::UnauthorizedError
      "Anthropic didn't accept this key. Check that you copied all of it and that it is still active."
    rescue RubyLLM::ForbiddenError, RubyLLM::PaymentRequiredError => error
      PROBLEMS.fetch(self.class.problem(error))
    rescue RubyLLM::Error
      "Anthropic didn't answer, so the key couldn't be checked. Nothing was saved. Try again in a minute."
    end

    # What a failed call means, in words for whoever asked. Nil when it has
    # nothing to do with the key.
    def explain(error)
      lasting = self.class.problem(error)
      return "#{PROBLEMS.fetch(lasting)} A team admin can fix this on the AI page." if lasting

      case error
      when RubyLLM::ContextLengthExceededError then nil
      when RubyLLM::RateLimitError then "Your team's Anthropic account takes no more requests right now. Try again in a minute."
      when RubyLLM::OverloadedError, RubyLLM::ServerError, RubyLLM::ServiceUnavailableError, RubyLLM::ConnectionError
        "Anthropic isn't answering right now. Try again in a minute."
      when RubyLLM::Error then "Anthropic couldn't handle that request on your team's key. Try again."
      end
    end

    def readable?
      api_key.present?
    rescue ActiveRecord::Encryption::Errors::Base
      false
    end

    # Why the key can't be used at all, in words for the person. Nil when it can.
    def unreadable = ("#{UNREADABLE} A team admin can save it again on the AI page." unless readable?)

    # Remembered for the AI page, unless the key was replaced meanwhile.
    def failed(error)
      problem = self.class.problem(error)
      note(problem: problem, problem_at: Time.current) if problem
    end

    def worked
      note(problem: nil, problem_at: nil) if problem
    end

    # to_json would otherwise write the key out.
    def serializable_hash(options = nil) = super.except("api_key")

    private

    def note(**values) = self.class.wiping { self.class.where(id: id).update_all(values) }
  end
end
