require "test_helper"

class WebhooksOutgoingEndpointSecurityTest < ActiveSupport::TestCase
  setup do
    @admin = create(:onboarded_user)
    @team = @admin.current_team
    @member = create(:onboarded_user)
    @team.memberships.create!(user: @member, role_ids: [])
  end

  def endpoint(url)
    Webhooks::Outgoing::Endpoint.new(team: @team, name: "Hook", url: url)
  end

  test "address checking is switched on for endpoint URLs" do
    assert BulletTrain::OutgoingWebhooks.advanced_hostname_security
  end

  test "endpoints pointing at this machine or the cloud metadata address are rejected" do
    %w[
      http://127.0.0.1/hook
      http://127.0.0.1:3000/hook
      http://169.254.169.254/latest/meta-data/
      http://localhost/hook
      http://LOCALHOST:8080/hook
      http://10.0.0.5/hook
      http://[::1]/hook
      ftp://example.com/hook
    ].each do |url|
      record = endpoint(url)
      assert_not record.valid?, "#{url} should be rejected"
      assert record.errors[:url].any?, url
    end
  end

  test "an endpoint on a public address is accepted" do
    record = endpoint("https://hooks.example.com/in")
    # No network in tests: answer the DNS lookup ourselves.
    record.define_singleton_method(:resolve_ip_from_authoritative) { |_hostname| "93.184.216.34" }
    assert record.valid?, record.errors.full_messages.to_sentence
  end

  test "only admins can manage endpoints" do
    record = endpoint("https://hooks.example.com/in")
    assert Ability.new(@admin).can?(:manage, record)
    assert Ability.new(@member).cannot?(:read, record)
    assert Ability.new(@member).cannot?(:create, record)
  end
end
