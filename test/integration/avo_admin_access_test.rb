require "test_helper"

# Locks in the contract described in config/routes/avo.rb: the Avo admin at
# /admin/avo is only reachable when the signed-in user's email is in the
# BulletTrain DEVELOPER_EMAILS allowlist (User#developer?). Self-hosters
# override DEVELOPER_EMAILS on their own boxes to grant access.
#
# This is integration-level on purpose — Avo is mounted as a Rails engine
# inside a Devise authenticate-on-mount constraint, and the controller-level
# tests in test/controllers/ don't exercise the engine routing path.
class AvoAdminAccessTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  # Stash + restore so we don't leak admin scope into sibling tests, which
  # rely on @example.com factory users being plain non-admin signups.
  setup do
    @original_developer_emails = ENV["DEVELOPER_EMAILS"]
  end

  teardown do
    if @original_developer_emails.nil?
      ENV.delete("DEVELOPER_EMAILS")
    else
      ENV["DEVELOPER_EMAILS"] = @original_developer_emails
    end
  end

  test "non-admin users are bounced from /admin/avo" do
    # An allowlist that doesn't include the factory user's email.
    ENV["DEVELOPER_EMAILS"] = "admin@example.com"
    user = create(:onboarded_user)
    refute user.developer?, "factory user should not be on the DEVELOPER_EMAILS allowlist"

    sign_in user
    get "/admin/avo"

    # The Devise `authenticate` constraint in config/routes/avo.rb fails for
    # this user, so the engine isn't mounted for them and Rails falls
    # through to the default 404 route. (We accept either a redirect or a
    # not-found response — both mean "you can't see the admin.")
    assert_includes [302, 404], response.status,
      "Expected non-admin to be redirected or 404'd from /admin/avo, got #{response.status}"
  end

  test "an admin user reaches /admin/avo home and a resource page" do
    user = create(:onboarded_user)
    # Add the factory user's email to the allowlist for the duration of this
    # test. BulletTrain's `developer?` uses `email_was` so we set it after
    # the user is created.
    ENV["DEVELOPER_EMAILS"] = user.email
    assert user.reload.developer?, "user should match the DEVELOPER_EMAILS allowlist"

    sign_in user

    # The operator dashboard is wired as the home page in
    # config/initializers/avo.rb, so /admin/avo redirects to it. Follow the
    # redirect so we land on a real rendered page rather than the 302.
    get "/admin/avo"
    follow_redirect! if response.redirect?
    assert_response :success,
      "Admin should reach the Avo home dashboard, got #{response.status}"

    # And the Users resource index should also render — spot check that the
    # resources aren't missing required model lookups.
    get "/admin/avo/resources/users"
    assert_response :success,
      "Admin should reach the Users resource index, got #{response.status}"
  end

  # Avo's dynamic router draws `resources <route_key>` for every registered
  # resource (see config/routes/dynamic_routes.rb in the avo gem), and each of
  # those routes points at an `Avo::<Plural>Controller` that we have to supply
  # ourselves in app/controllers/avo/. If a resource is added without its
  # matching controller, the route 500s at request time with
  # `uninitialized constant Avo::<Plural>Controller` — which is exactly how
  # /admin/avo/resources/suppressions and .../deliveries blew up in production.
  # This guards every resource index at once so a missing controller is caught
  # in CI instead of Sentry.
  test "every Avo resource index renders for an admin" do
    user = create(:onboarded_user)
    ENV["DEVELOPER_EMAILS"] = user.email
    assert user.reload.developer?, "user should match the DEVELOPER_EMAILS allowlist"

    sign_in user

    resources = Avo::Resources::ResourceManager.fetch_resources
    assert resources.any?, "expected Avo to have registered resources"

    resources.each do |resource|
      get "/admin/avo/resources/#{resource.route_key}"
      assert_response :success,
        "Admin should reach the #{resource.route_key} resource index " \
        "(needs Avo::#{resource.route_key.camelize}Controller), got #{response.status}"
    end
  end

  test "an unauthenticated visitor cannot reach /admin/avo" do
    ENV["DEVELOPER_EMAILS"] = "anyone@example.com"
    get "/admin/avo"

    # Devise's `authenticate :user, ...` constraint fails before checking
    # the lambda when there's no signed-in user, so we get the same router
    # fall-through (redirect-to-sign-in or 404 depending on how Devise is
    # wired). The contract: not-success.
    assert_not response.successful?,
      "Unauthenticated visitor should not get a 200 from /admin/avo (got #{response.status})"
  end

  test "a team's page says what it may use of the AI and what it used" do
    user = create(:onboarded_user)
    ENV["DEVELOPER_EMAILS"] = user.email
    user.update_columns(email_verified_at: Time.current)
    sign_in user

    get "/admin/avo/resources/teams/#{user.current_team.id}"
    assert_includes response.body, "No limit"

    user.current_team.update!(ai_monthly_limit: 3)
    AI::Allowance.new(user.current_team).add(5, reference: "stripe:pi_1")
    get "/admin/avo/resources/teams/#{user.current_team.id}"
    assert_includes response.body, "$0.00 used this month, $3.00 a month, $5.00 bought and left"
  end

  test "an admin takes somebody off for good, and can put them back" do
    ENV["DEVELOPER_EMAILS"] = "admin@example.com"
    sign_in create(:onboarded_user, email: "admin@example.com")
    reader = create(:team).subscribers.create!(email: "reader@example.com")

    patch "/admin/avo/resources/subscribers/#{reader.id}", params: {subscriber: {subscribed: "0"}}
    refute reader.reload[:subscribed]
    assert reader.unsubscribed_at

    patch "/admin/avo/resources/subscribers/#{reader.id}", params: {subscriber: {subscribed: "1"}}
    assert reader.reload[:subscribed]
    assert_nil reader.unsubscribed_at
  end
end
