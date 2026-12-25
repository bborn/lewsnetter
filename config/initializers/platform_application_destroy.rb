# Bullet Train's Platform::Application#destroy_user finds the agent user
# through the agent's membership, and raises when there is none. Two of our
# paths leave an application without one:
#
# - Team destroys its memberships before its platform_applications, so the
#   membership is gone when a team with a sync token is deleted.
# - Oauth::RegistrationsController creates MCP clients with no team, so the
#   membership is never saved (the agent user and its token are).
#
# Fall back to the application's own agent user (has_one :user) so the
# application and its agent are still cleaned up.
Rails.application.config.to_prepare do
  Platform::Application.class_eval do
    def destroy_user
      former_user = membership&.user || user
      membership&.nullify_user
      former_user&.destroy
    end
  end
end
