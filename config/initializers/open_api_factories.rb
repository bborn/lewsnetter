# The OpenAPI document (/api/v1/openapi.yaml) builds its examples with
# FactoryBot from test/factories. The production image installs
# factory_bot (the Dockerfile only leaves out the development group), but
# Rails only requires it in test, so load the gem and the definitions the
# first time the document renders. Examples are built, never saved.
module OpenApiFactories
  LOCK = Mutex.new

  def self.load!
    return if defined?(FactoryBot.factories) && FactoryBot.factories.any?

    LOCK.synchronize do
      return if defined?(FactoryBot.factories) && FactoryBot.factories.any?

      require "factory_bot"
      path = Rails.root.join("test/factories").to_s
      FactoryBot.definition_file_paths |= [path]
      FactoryBot.find_definitions
    end
  end
end

Rails.application.config.to_prepare do
  Api::OpenApiController.before_action { OpenApiFactories.load! }
end
