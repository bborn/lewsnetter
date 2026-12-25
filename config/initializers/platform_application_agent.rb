# frozen_string_literal: true

# Bullet Train gives every Platform::Application an agent: a User, an admin
# Membership on the application's team, and a "Default Access Token". Its
# callbacks assume the membership is always there, and here it isn't:
#
#   - Deleting a team destroys its memberships before its applications, so
#     `membership.user` raised on nil and the team couldn't be deleted.
#   - MCP clients register themselves (POST /oauth/register) before they have a
#     team. A membership can't be saved without one, but the user and token
#     were, and deleting the client later raised the same error. These clients
#     act for the person who authorizes them, so they need no agent.
#
# Clients registered before this fix still have their agent user, so
# destroy_user removes the user even when there is no membership.
module PlatformApplicationAgent
  def create_user_and_membership
    super unless team_id.nil?
  end

  def create_access_token
    super if user
  end

  def update_user_and_membership
    super if user
  end

  def destroy_user
    return super if membership&.persisted?

    user&.destroy
  end
end

Rails.application.config.to_prepare do
  Platform::Application.prepend(PlatformApplicationAgent)
end
