class Ability
  include CanCan::Ability
  include Roles::Permit

  if billing_enabled?
    include Billing::AbilitySupport
  end

  def initialize(user)
    if user.present?

      # permit is a Bullet Train created "magic" method. It parses all the roles in `config/roles.yml` and automatically inserts the appropriate `can` method calls here
      permit user, through: :memberships, parent: :team

      # INDIVIDUAL USER PERMISSIONS.
      can :manage, User, id: user.id
      can :read, User, id: user.collaborating_user_ids
      can :destroy, Membership, user_id: user.id
      # Invitations come from the admin role (config/models/roles.yml). An invitation carries
      # the roles an admin chose and its uuid is the accept token, so it is not granted to every member.

      can :create, Team

      # We only allow users to work with the access tokens they've created, e.g. those not created via OAuth2.
      can :manage, Platform::AccessToken, application: {team_id: user.team_ids}, provisioned: true

      can :manage, Chat, team_id: user.team_ids, user_id: user.id
      can :manage, Message, chat: {team_id: user.team_ids, user_id: user.id}

      if stripe_enabled?
        can [:read, :create, :destroy], Oauth::StripeAccount, user_id: user.id
        can :manage, Integrations::StripeInstallation, team_id: user.team_ids
        can :destroy, Integrations::StripeInstallation, oauth_stripe_account: {user_id: user.id}
      end

      # 🚅 super scaffolding will insert any new oauth providers above.

      if billing_enabled?
        apply_billing_abilities user

        # Prices are chosen when a subscription is created and kept in sync by
        # Stripe webhooks, so these records are read-only for team members.
        cannot [:create, :update, :destroy], Billing::Subscriptions::IncludedPrice
        cannot [:create, :update, :destroy], Billing::Stripe::Subscription
        cannot :update, Billing::Subscription
      end

      if user.developer?
        # the following admin abilities were added by super scaffolding.
      end
    end
  end
end
