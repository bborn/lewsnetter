require "test_helper"
require "support/fake_dns"

# Typing a link host on the Email Sending page, and proving it.
class Account::LinkHostProofTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include FakeDns

  OLD = "email.brand.example"
  HOST = "news.brand.example"
  TAKEN = /is another team's link host/

  setup do
    Rails.cache.clear
    @user = create(:onboarded_user)
    @team = @user.current_team
    @config = @team.create_ses_configuration!(region: "us-east-1", unsubscribe_host: OLD)
    sign_in @user
  end

  teardown { Rails.cache.clear }

  test "a new host waits for its record, and emails keep the old one" do
    save(" News.Brand.example. ", region: "us-west-2")
    assert_redirected_to page
    assert_equal [OLD, HOST, "us-west-2"], hosts + [@config.region]
    assert_equal ["_link-host.#{HOST}."], @asked, "one look right after saving"
    assert_equal OLD, UnsubscribeUrlHelper.host_for(team: Team.find(@team.id))
    assert_equal [OLD], LinkHost.pluck(:host)

    follow_redirect!
    assert_select "input[name='team_ses_configuration[unsubscribe_host]'][value='#{HOST}']"
    assert_select "[data-link-host=pending][data-controller=focus-in-view]", /One more step for #{HOST}/o do
      assert_select "dd", "TXT"
      assert_select "dd", "_link-host.#{HOST}"
      assert_select "dd", LinkHostProof.record_value(@team, HOST)
      assert_select "p", /Until then they stay on #{OLD}\./o
      assert_select "button[form=check-link-host]", "Check now"
    end
    assert_select "form#check-link-host[method=post][action='#{check_path}']"
    assert_select "[data-link-host-status]", 0

    2.times { get page }
    assert_equal 1, @asked.size, "looking at the page asks nothing"
    assert_select "[data-link-host=pending]:not([data-controller])"
    save(HOST, region: "us-east-1")
    assert_equal [1, "us-east-1"], [@asked.size, @config.reload.region]
  end

  test "each thing a check can find" do
    save(HOST)
    {[] => [/We can't see the record yet/, "missing"], [Resolv::ResolvError] => [/DNS didn't answer/, "no_answer"],
     ["team-<b>x</b>"] => [/another value:\s+team-<b>x<\/b>/, "other"]}.each do |values, (text, status)|
      record(HOST, *values)
      check
      assert_select "[data-link-host-status=#{status}]", text
      assert_select "[data-link-host-status] b", 0
      assert_equal [OLD, HOST], hosts
      get page
      assert_select "[data-link-host-status]", 0
    end

    proof(@team, HOST)
    check
    assert_select "[data-link-host-status=found][data-controller=focus-in-view]", "We found the record. Links in your emails now use #{HOST}."
    assert_select "[data-link-host=pending]", 0
    assert_equal [HOST, nil], hosts
    assert_equal HOST, UnsubscribeUrlHelper.host_for(team: Team.find(@team.id))
    assert_equal [OLD, HOST], LinkHost.order(:id).pluck(:host)
  end

  test "a record that is there already is found when the host is saved" do
    proof(@team, HOST)
    save(HOST)
    assert_equal [HOST, nil], hosts
    follow_redirect!
    assert_select "[data-link-host-status=found]"
  end

  test "hosts that need no proof" do
    save(HOST)
    save(OLD)
    assert_equal [OLD, nil], hosts, "the one in use"
    save(HOST)
    save("")
    assert_equal ["", nil], hosts
    save(HOST)
    save("Email.Brand.example")
    assert_equal [OLD, nil], hosts, "one it had before"
    assert_equal 3, @asked.size
  end

  test "hosts that can't be, and what was typed stays" do
    other = create(:team, name: "Acme Post")
    other.create_ses_configuration!(region: "us-east-1", unsubscribe_host: "taken.example")
    save("waiting.example")
    {"Taken.example" => TAKEN, "https://a.example/" => /is invalid/, "#{"a." * 120}example" => /is too long \(maximum is 240 characters\)/}.each do |typed, error|
      asked = @asked.size
      save(typed)
      assert_response :unprocessable_entity
      assert_select "p.text-red-500", error
      assert_select "input[name='team_ses_configuration[unsubscribe_host]'][value='#{typed}']"
      assert_equal [[OLD, "waiting.example"], asked], [hosts, @asked.size]
      assert_no_match(/Acme Post/, response.body)
    end
  end

  test "two teams wait for one host: the first proof wins" do
    other = create(:team, name: "Acme Post")
    theirs = other.create_ses_configuration!(region: "us-east-1", pending_unsubscribe_host: HOST)
    save(HOST)
    follow_redirect!
    assert_no_match(/Acme Post|another team/, response.body)
    assert_not_equal LinkHostProof.record_value(other, HOST), LinkHostProof.record_value(@team, HOST)

    assert theirs.prove_link_host(HOST)
    proof(@team, HOST)
    post check_path
    assert_response :unprocessable_entity
    assert_select "p.text-red-500", TAKEN
    assert_select "input[name='team_ses_configuration[unsubscribe_host]'][value='#{HOST}']"
    assert_equal [OLD, HOST], hosts
    assert_equal [other.id], LinkHost.where(host: HOST).pluck(:team_id)
  end

  test "another host typed while DNS was asked isn't used" do
    save(HOST)
    proof(@team, HOST)
    @while_asking = -> { Team::SesConfiguration.find(@config.id).update!(pending_unsubscribe_host: "other.example") }
    check
    assert_equal [OLD, "other.example"], hosts
    assert_select "[data-link-host-status]", 0
    assert_select "[data-link-host=pending]", /other\.example/

    proof(@team, "other.example")
    @while_asking = -> { Team::SesConfiguration.find(@config.id).update!(pending_unsubscribe_host: nil) }
    check
    assert_equal [OLD, nil], hosts
    assert_select "[data-link-host-status]", 0
  end

  test "only who may manage the settings can check" do
    save(HOST)
    proof(@team, HOST)
    asked = @asked.size
    [[], ["editor"]].each do |roles|
      teammate = create(:onboarded_user)
      create(:membership, user: teammate, user_email: teammate.email, team: @team, role_ids: roles)
      sign_in teammate
      post check_path
      assert_response :redirect
    end
    sign_in create(:onboarded_user)
    post check_path
    assert_response :redirect
    sign_out :user
    post check_path
    assert_redirected_to new_user_session_url
    assert_equal [[OLD, HOST], asked], [hosts, @asked.size]
  end

  test "ten looks a minute per team, and saving still works after that" do
    save(HOST)
    9.times { post check_path }
    assert_equal 10, @asked.size
    post check_path
    assert_redirected_to page
    assert_equal "You've checked several times. Please try again in a minute.", flash[:alert]
    save("other.example")
    assert_equal [OLD, "other.example"], hosts
    assert_equal 10, @asked.size
    follow_redirect!
    assert_select "[data-link-host=pending]"

    travel 61.seconds
    post check_path
    assert_equal 11, @asked.size
  end

  test "a check without a pending host does nothing" do
    post check_path
    assert_redirected_to page
    assert_empty @asked
  end

  test "without a name yet, the page doesn't make one" do
    keys = %w[ALLOWED_HOSTS BASE_URL CUSTOMER_DOMAIN]
    before = ENV.to_h.slice(*keys)
    @config.update!(unsubscribe_host: "", pending_unsubscribe_host: HOST)
    get page
    assert_select "[data-link-host=pending]", /Until then they stay on #{Regexp.escape(UnsubscribeUrlHelper.host_for(team: nil))}/
    ENV.update("ALLOWED_HOSTS" => "www.example.com", "BASE_URL" => "https://www.example.com", "CUSTOMER_DOMAIN" => "example.net")
    get page
    assert_select "[data-link-host=pending]", /Until then they stay as they are/
    assert_equal 0, LinkHost.where.not(customer_domain: nil).count
    name = LinkHost.customer_host(@team, "example.net")
    get page
    assert_select "[data-link-host=pending]", /Until then they stay on #{name}/
  ensure
    keys.each { |key| ENV[key] = before[key] }
  end

  private

  def page = account_team_email_sending_path(@team)

  def check_path = account_team_check_link_host_email_sending_path(@team)

  def save(host, **others) = patch(page, params: {team_ses_configuration: {unsubscribe_host: host, **others}})

  def check
    post check_path
    assert_redirected_to page
    follow_redirect!
  end

  def hosts = @config.reload.values_at(:unsubscribe_host, :pending_unsubscribe_host)
end
