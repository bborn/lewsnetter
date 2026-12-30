Rails.application.routes.draw do
  # Rails 8 default health endpoint used by Kamal's proxy + load balancers.
  # Returns 200 if the app can boot; otherwise 500. BulletTrain's stock
  # routes.rb doesn't include this — adding it here keeps the deploy
  # healthcheck wired correctly.
  get "up" => "rails/health#show", :as => :rails_health_check

  # Public signup lockdown. Lewsnetter is in private alpha; only invited
  # users (via the BulletTrain invitation flow at /account/teams/:id/
  # invitations/new) can create an account. The Devise sign-up form +
  # POST endpoint are both shadowed to a redirect.
  #
  # To open the gates: set LEWSNETTER_PUBLIC_SIGNUPS=true in kamal env and
  # redeploy. Sign-in / password reset / invitations are unaffected.
  unless ActiveModel::Type::Boolean.new.cast(ENV["LEWSNETTER_PUBLIC_SIGNUPS"])
    get "/users/sign_up", to: redirect("/users/sign_in?signup_disabled=1")
    post "/users", to: redirect("/users/sign_in?signup_disabled=1")
  end

  # Public unsubscribe endpoint. Mounted BEFORE the BulletTrain engines so it
  # can be hit without authentication. GET (link click) asks first, POST (that
  # page's button and RFC 8058 one-click) unsubscribes.
  get "/unsubscribe/:token", to: "unsubscribe#show", as: :unsubscribe
  post "/unsubscribe/:token", to: "unsubscribe#update"

  # Public pages of a team's sign-up forms, and the link in the confirmation
  # email. No sign-in, no cookie, and no script except at /check. See Signups::BaseController.
  scope module: "signups", format: false do
    get "/f/:slug", to: "pages#show"
    post "/f/:slug", to: "pages#create"
    get "/f/:slug/sent", to: "pages#sent"
    get "/f/:slug/check", to: "pages#check"
    get "/f/:slug/welcome", to: "pages#welcome"
    get "/f/:slug/style.css", to: "pages#style"
    get "/f/:slug/logo", to: "pages#logo"
    get "/f/:slug/seen.gif", to: "pages#seen"
    get "/check/:token", to: "checks#show"
    post "/check/:token", to: "checks#update"
    get "/confirm/style.css", to: "confirmations#style"
    get "/confirm/:token", to: "confirmations#show"
    post "/confirm/:token", to: "confirmations#update"
    get "/confirm/:token/stop", to: "confirmations#stop"
    post "/confirm/:token/stop", to: "confirmations#refuse"
  end

  # Public legal pages. Mounted at the top level so they're reachable
  # without auth + linkable from the landing-page footer.
  get "/privacy", to: "legal#privacy", as: :privacy
  get "/terms", to: "legal#terms", as: :terms
  get "/dpa", to: "legal#dpa", as: :dpa
  get "/acceptable-use", to: "legal#acceptable_use", as: :acceptable_use

  # Public pricing + product facts, and the files crawlers look for.
  get "/pricing", to: "public/pages#pricing", as: :pricing
  get "/facts", to: "public/pages#facts", as: :facts
  # Marketing content: these answer 404 unless MARKETING_BASE_URL is set.
  get "/guides", to: "public/guides#index", as: :guides
  get "/guides/send-newsletter-from-claude", to: "public/guides#send_from_claude", as: :send_from_claude_guide
  get "/data/newsletter-sending-cost", to: "public/guides#sending_cost", as: :sending_cost
  get "/robots.txt", to: "public/discovery#robots", format: false
  get "/sitemap.xml", to: "public/discovery#sitemap", format: false
  get "/llms.txt", to: "public/discovery#llms", format: false

  # Public SNS webhook for SES bounce + complaint notifications. Mounted
  # BEFORE the BulletTrain engines so SNS can hit it without auth. Each
  # tenant points their SNS topic at this URL; routing back to the right
  # team happens via Team::SesConfiguration topic ARN lookup.
  post "/webhooks/ses/sns", to: "webhooks/ses/sns#create"

  # Public email-tracking endpoints. Open pixel and click redirect — no auth,
  # token-signed. These live OUTSIDE the Account:: namespace so emails sent
  # into the wild can hit them from any client without a session. See
  # Tracking::OpensController + Tracking::ClicksController for the contract.
  # The `.gif` suffix on the open route follows the standard pixel filename
  # convention (some image-blocking heuristics + MTAs treat a `.gif` URL
  # differently from an extension-less endpoint).
  get "/track/o/:token.gif", to: "tracking/opens#show", as: :tracking_open, format: false, constraints: {token: /[^\/]+/}
  # The click token is standard base64 from MessageVerifier, so it can contain
  # "/". A segment constraint of [^/]+ made URL generation raise for any link
  # whose token had one, so the glob lets slashes through.
  get "/track/c/*token", to: "tracking/clicks#show", as: :tracking_click, format: false, constraints: {token: /.+/}

  # Email image redirect — permanent, branded URL for an EmailImage. No auth,
  # signed-id token. Lives outside Account:: so an email in any inbox can hit
  # it on the team's branded host. EmailImagesController 302s to a fresh,
  # short-lived signed R2 URL — which is why the email_media bucket stays
  # private (no public access / custom domain needed). Short path keeps the
  # `<mj-image src>` compact.
  get "/e/:id", to: "email_images#show", as: :email_image_file, constraints: {id: /[^\/]+/}

  # OAuth 2.1 discovery + RFC 7591 dynamic client registration for MCP.
  # Mounted BEFORE the BulletTrain engines so they're publicly readable
  # (no Devise auth required to fetch the metadata or register a client).
  # See app/controllers/well_known_controller.rb and
  # app/controllers/oauth/registrations_controller.rb.
  get "/.well-known/oauth-protected-resource", to: "well_known#oauth_protected_resource"
  get "/.well-known/oauth-authorization-server", to: "well_known#oauth_authorization_server"
  post "/oauth/register", to: "oauth/registrations#create"

  # MCP server. Token-authed via Mcp::DoorkeeperAuth middleware (composed
  # inline below). Mounted BEFORE the BulletTrain engines so it skips
  # Devise/CSRF and runs as a pure Rack endpoint. Routes POST + GET to
  # the same Rack app — GET is used by clients that upgrade to SSE for
  # streamable HTTP.
  mount Rack::Builder.new {
    use Mcp::DoorkeeperAuth
    run ->(env) { Mcp::Server.rack_app.call(env) }
  } => "/mcp"

  # Email verification. The GET is the link in the email; the POST sends
  # a fresh link. Both need the signed-in user. See
  # EmailVerificationsController.
  get "/verify_email", to: "email_verifications#show", as: :verify_email
  post "/verify_email", to: "email_verifications#create", as: :resend_email_verification

  # See `config/routes/*.rb` to customize these configurations.
  draw "concerns"
  draw "devise"
  draw "sidekiq"
  draw "avo"

  # `collection_actions` is automatically super scaffolded to your routes file when creating certain objects.
  # This is helpful to have around when working with shallow routes and complicated model namespacing. We don't use this
  # by default, but sometimes Super Scaffolding will generate routes that use this for `only` and `except` options.
  collection_actions = [:index, :new, :create] # standard:disable Lint/UselessAssignment

  # This helps mark `resources` definitions below as not actually defining the routes for a given resource, but just
  # making it possible for developers to extend definitions that are already defined by the `bullet_train` Ruby gem.
  # TODO Would love to get this out of the application routes file.
  extending = {only: []}

  scope module: "public" do
    # To keep things organized, we put non-authenticated controllers in the `Public::` namespace.
    # The root `/` path is routed to `Public::HomeController#index` by default. You can set it
    # to whatever you want by doing something like this:
    # root to: "my_new_root_controller#index"
  end

  namespace :webhooks do
    namespace :incoming do
      namespace :oauth do
        # 🚅 super scaffolding will insert new oauth provider webhooks above this line.
      end
    end
  end

  namespace :api do
    draw "api/v1"
    # 🚅 super scaffolding will insert new api versions above this line.
  end

  # Friendlier-than-404 redirect for bare shallow paths. BulletTrain's shallow
  # routes only mount `/account/:resource/:id` (show/edit/destroy) and the
  # bare `/account/:resource` lives under a team scope. We send users to
  # /account so they can pick a team rather than face a hard 404. No UI in
  # the app links here today; this is for hand-typed URLs and stale bookmarks.
  get "/account/campaigns", to: redirect("/account")
  get "/account/segments", to: redirect("/account")
  get "/account/subscribers", to: redirect("/account")
  get "/account/email_templates", to: redirect("/account")
  get "/account/sender_addresses", to: redirect("/account")

  namespace :account do
    shallow do
      # The account root `/` path is routed to `Account::Dashboard#index` by default. You can set it
      # to whatever you want by doing something like this:
      # root to: "some_other_root_controller#index", as: "dashboard"

      # user-level onboarding tasks.
      namespace :onboarding do
        # routes for standard onboarding steps are configured in the `bullet_train` gem, but you can add more here.
      end

      # user specific resources.
      resources :users, extending do
        namespace :oauth do
          # 🚅 super scaffolding will insert new oauth providers above this line.
        end

        # routes for standard user actions and resources are configured in the `bullet_train` gem, but you can add more here.
      end

      # team-level resources.
      resources :teams, extending do
        # routes for many teams actions and resources are configured in the `bullet_train` gem, but you can add more here.

        # add your resources here.

        resources :invitations, extending do
          # routes for standard invitation actions and resources are configured in the `bullet_train` gem, but you can add more here.
        end

        resources :memberships, extending do
          # routes for standard membership actions and resources are configured in the `bullet_train` gem, but you can add more here.
        end

        namespace :integrations do
          # 🚅 super scaffolding will insert new integration installations above this line.
        end

        # Variables (built-ins + custom_attribute keys) available for
        # campaign interpolation. Drives the "Insert variable" picker on
        # the campaign edit form.
        get :variables, to: "team_variables#index", as: :variables

        # Global Cmd+K command palette search. Returns grouped JSON across
        # subscribers / companies / segments / campaigns / email templates /
        # sender addresses. See Account::SearchController +
        # Account::Search service.
        get :search, to: "search#index", as: :search

        resources :subscribers do
          collection do
            # Typeahead JSON for the "Preview as" autocomplete on the campaign
            # show page. See Account::SubscribersController#search.
            get :search
          end
          resources :events
        end

        # Subscribers::Import — CSV upload + background processing. A sibling
        # of subscribers (not nested under) because imports are tenant-scoped,
        # not subscriber-scoped.
        namespace :subscribers do
          resources :imports, only: %i[index new create show]
          resource :download, only: :create
        end

        resources :segments do
          collection do
            post :preview, to: "segments#preview"
          end
        end

        # Per-team suppression list. Collection-only routes — there's no
        # show/edit (the row is meaningful as-recorded; corrections are
        # remove + re-add). See Account::SuppressionsController.
        resources :suppressions, only: [:index, :create, :destroy]

        # Automated multi-step flows (Intercom Series replacement). Gated
        # per team by teams.sequences_enabled — see Account::SequencesController.
        resources :sequences do
          resources :sequence_steps, path: "steps", except: [:index, :show]
        end

        # Sign-up forms. teams.signup_forms_enabled turns them off for one team, see
        # Account::SignupFormsController. Their public pages are at the top.
        resources :signup_forms do
          member do
            post :preview
            post :download
          end
        end

        resources :email_templates do
          member do
            get :preview_frame
            post :replace_sample
            # Drag/paste/toolbar image upload from the MJML code editor.
            # Attaches a file to the template's assets collection and
            # returns JSON { url, name, ... } so the editor can splice
            # <mj-image src="…"/> at the cursor.
            post "assets", to: "email_templates#upload_asset", as: :upload_asset
            # Asset deletes are scoped per-template so the asset_id in
            # the URL refers to an ActiveStorage::Attachment row. We
            # `purge_later` rather than `purge` so a slow storage delete
            # doesn't block the redirect.
            delete "assets/:asset_id", to: "email_templates#destroy_asset", as: :asset
          end
        end
        resources :campaigns do
          # The block email editor. Starting an email is gated per team
          # by teams.email_builder_enabled.
          collection do
            post :editor, to: "campaigns/editors#create"
            # What a new email can start from, and what one template looks like in the team's brand.
            get "editor/new", to: "campaigns/editors#new", as: :new_editor
            get "editor/templates/:template", to: "campaigns/editors#template", as: :editor_template
            get "editor/templates/:template/email", to: "campaigns/editors#template_email", as: :editor_template_email
          end
          member do
            get :editor, to: "campaigns/editors#show"
            get "editor/people", to: "campaigns/editors#people", as: :editor_people
            # The email as saved, and the chat with the agent about it.
            get "editor/email", to: "campaigns/editors#email", as: :editor_email
            get "editor/chat", to: "campaigns/editors#chat", as: :editor_chat
            post "editor/chat", to: "campaigns/editors#start_chat"
            patch :editor, to: "campaigns/editors#update"
            post :send_now
            post :resume_send
            post :cancel_resume
            post :schedule
            post :unschedule
            post :test_send
            post :preview_as
            post :draft, to: "campaign_drafts#create"
            get :postmortem, to: "campaign_postmortems#show"
            # GET serves the saved-state preview (used as an iframe `src` for
            # backwards compat and direct linking). POST accepts in-memory
            # form values so the editor can live-render without persisting.
            get :preview_frame
            post :preview_frame
            # Drag-and-drop image upload from the markdown editor. Attaches a
            # file to the campaign's assets collection and returns JSON
            # { url, name } so the editor can splice `![name](url)` at the
            # cursor.
            post "assets", to: "campaigns#upload_asset", as: :upload_asset
            # See email_templates above — same purge_later pattern.
            delete "assets/:asset_id", to: "campaigns#destroy_asset", as: :asset
          end

          # Per-campaign recipient drill-down (paginated HTML table) and CSV
          # export. Nested namespace keeps the parent CampaignsController lean
          # — Deliveries are read-only from this surface; bounce/complaint
          # state lands via SNS, not via the dashboard.
          resources :deliveries, only: [:index],
            controller: "campaigns/deliveries"
        end
        resources :sender_addresses do
          member do
            post :recheck
            # Adds the address to SES (or re-uses an existing identity)
            # which triggers SES to send a verification email. Surfaced
            # on the show page when the address isn't yet verified (U11).
            post :verify_with_ses
          end
        end

        resources :chats, only: [:index, :show, :create, :destroy]

        # How the team's block emails look. For teams with block
        # emails (Team#block_emails?).
        resource :brand, only: [:show, :update], controller: "brand_kits" do
          post :picture
          resources :readings, only: [:create, :show], controller: "brand_readings", shallow: false
        end

        # The team's own key for the AI.
        resource :ai, only: [:show, :update, :destroy], controller: "ai_keys"
        # Extra AI it can buy.
        resources :ai_packs, only: [:create, :show], shallow: false

        # Singleton "Email Sending" page — there's at most one
        # Team::SesConfiguration per team. We use member routes rather than
        # a `resource :email_sending` so the URLs read naturally
        # (/account/teams/:team_id/email_sending) and we have explicit verbs
        # for verify + import_identity.
        get "email_sending", to: "email_sending#show", as: :email_sending
        patch "email_sending", to: "email_sending#update"
        put "email_sending", to: "email_sending#update"
        post "email_sending/verify", to: "email_sending#verify", as: :verify_email_sending
        post "email_sending/check_link_host", to: "email_sending#check_link_host", as: :check_link_host_email_sending
        post "email_sending/verify_sns", to: "email_sending#verify_sns", as: :verify_sns_email_sending
        post "email_sending/import_identity", to: "email_sending#import_identity", as: :import_identity_email_sending

        # Developers — friendly setup for the lewsnetter-rails gem (one-click
        # API token + paste-ready initializer snippet). The raw Platform UI
        # is still available at /account/teams/:slug/platform/applications
        # for power users; this is the curated path.
        get "developers", to: "developers#show", as: :developers
        post "developers/create_sync_app", to: "developers#create_sync_app", as: :create_sync_app_developers
        delete "developers/tokens/:id", to: "developers#revoke_token", as: :revoke_token_developers

        # SES setup wizard — the guided 4-step path for getting a brand-new
        # team from "no credentials" to "first verified send". See
        # Account::EmailSendingSetupController. Reachable any time; auto-
        # advances based on current state so users can drop out + resume.
        get "email_sending/setup", to: "email_sending_setup#show", as: :setup_email_sending
        patch "email_sending/setup", to: "email_sending_setup#update_credentials"
        post "email_sending/setup/domain", to: "email_sending_setup#submit_domain", as: :setup_domain_email_sending
        get "email_sending/setup/domain_status", to: "email_sending_setup#domain_status", as: :setup_domain_status_email_sending
        post "email_sending/setup/test", to: "email_sending_setup#send_test", as: :setup_test_email_sending
      end
    end
  end
end
