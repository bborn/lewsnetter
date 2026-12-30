# frozen_string_literal: true

require "test_helper"
require "support/host_settings"

# CUSTOMER_DOMAIN, and what any customer's host answers with.
class CustomerHostsTest < ActionDispatch::IntegrationTest
  include HostSettings

  BASE_HOST = "post.acme.example"
  OWN_HOST = "email.brand.example"

  setup do
    # As in production. This is what gives the unsubscribe page a session.
    ActionController::Base.allow_forgery_protection = true
    set("CUSTOMER_DOMAIN" => "example.net")
    @acme = create(:team, name: "Acme Post")
    @brand = create(:team, name: "Brand")
    @brand.create_ses_configuration!(region: "us-east-1", unsubscribe_host: OWN_HOST)
  end

  teardown { ActionController::Base.allow_forgery_protection = false }

  test "a team's links go to its own host, or to its name under the domain" do
    assert_equal "acme-post.example.net", host_for(@acme)
    assert_equal "acme-post.example.net", host_for(@acme, default_host: BASE_HOST)
    assert_equal OWN_HOST, host_for(@brand)
    assert_equal 1, LinkHost.where(team: @brand).count

    config = @brand.ses_configuration
    config.update!(unsubscribe_host: "")
    assert_equal "brand.example.net", host_for(@brand.reload)

    set("CUSTOMER_DOMAIN" => nil)
    assert_equal BASE_HOST, host_for(@acme, default_host: BASE_HOST)
  end

  test "a rendered campaign has nothing on the app's own host" do
    campaign = campaign_for(@acme)
    subscriber = person(@acme)
    html = CampaignRenderer.new(campaign: campaign, subscriber: subscriber, delivery: delivery_for(campaign, subscriber)).call.html
    hosts = html.scan(%r{https?://([^/"\s]+)/(?:track|unsubscribe|e)/}).flatten.uniq
    assert_equal ["acme-post.example.net"], hosts
    refute_includes html, Rails.application.config.action_mailer.default_url_options[:host] + "/"
  end

  test "asking for every link of an email looks the name up once" do
    host_for(@acme)
    team = Team.find(@acme.id)
    team.ses_configuration
    assert_equal 1, capture_sql { 5.times { host_for(team) } }.grep(/link_hosts/).size
  end

  test "links sent on an earlier host keep opening" do
    link = unsubscribe_link(@brand)
    old_image = image_path(@brand)
    @brand.ses_configuration.update!(unsubscribe_host: "news.brand.example")
    [OWN_HOST, "news.brand.example", BASE_HOST].each do |host|
      ask :get, link, host
      assert_response :success, host
      ask :get, old_image, host
      assert_response :found, host
    end
  end

  test "after a team is deleted its image and its unsubscribe link still open on its hosts" do
    acme_host = host_for(@acme)
    links = {acme_host => [unsubscribe_link(@acme), image_path(@acme)], OWN_HOST => [unsubscribe_link(@brand), image_path(@brand)]}
    other = create(:team, name: "Third")
    host_for(other)
    @acme.destroy!
    @brand.destroy!
    links.each do |host, (unsubscribe, image)|
      ask :get, unsubscribe, host
      assert_response :success, host
      ask :get, image, host
      assert_response :found, host
      ask :get, URI(response.location).request_uri, host
      assert_response :success, host
      assert_equal "image/png", response.media_type
      # It is nobody's now, so it isn't another customer's either.
      ask :get, image, "third.example.net"
      assert_response :not_found
    end
    assert_nil EmailImage.where(team_id: nil).first.public_url
  end

  test "a name nobody has, or anything deeper, is refused" do
    host_for(@acme)
    %w[nobody.example.net example.net a.acme-post.example.net acme-post.example.net.evil.example].each do |host|
      ask :get, unsubscribe_link(@acme), host
      assert_response :not_found, host
      assert_equal "Not Found\n", response.body, host
    end
  end

  test "forged hosts don't reach a customer's pages, nor a customer's host the app" do
    name = host_for(@acme)
    link = unsubscribe_link(@acme)
    [["evil.example", name], [name, "evil.example"], [name, "#{name}, evil.example"]].each do |host, forwarded|
      ask :get, link, host, "X-Forwarded-Host" => forwarded
      assert_response :not_found
    end
    ask :get, "/users/sign_in", BASE_HOST, "X-Forwarded-Host" => name
    assert_response :not_found
    ask :get, "/users/sign_in", name, "X-Forwarded-Host" => BASE_HOST
    assert_response :not_found
  end

  test "every page on a customer's host is without cookies and locked down" do
    campaign = campaign_for(@brand)
    delivery = delivery_for(campaign, person(@brand))
    disk = open_disk_link(@brand, OWN_HOST)
    paths = [unsubscribe_link(@brand), "/unsubscribe/broken", "/track/o/x.gif", "/track/c/x", "/track/c/#{delivery.signed_click_token(url: "https://shop.example/a")}",
      image_path(@brand), "/e/broken", disk, "/icon.svg", "/assets/none.css"]
    [OWN_HOST, host_for(@acme)].product(paths).each do |host, path|
      ask :get, path, host, "Cookie" => "#{Rails.application.config.session_options[:key]}=forged"
      assert_nil response.headers["set-cookie"], path
      policy = response.headers["content-security-policy"]
      ["default-src 'none'", "form-action 'self'", "frame-ancestors 'none'", "base-uri 'none'"].each { assert_includes policy, it, path }
      refute_match(/script-src|unsafe|\*/, policy)
      assert_equal "nosniff", response.headers["x-content-type-options"], path
      assert_equal "strict-origin", response.headers["referrer-policy"], path
    end

    ask :get, unsubscribe_link(@brand), BASE_HOST
    assert_nil response.headers["content-security-policy"]
    assert response.headers["set-cookie"]
  end

  test "the app doesn't see a cookie sent to a customer's host" do
    seen = []
    app = ->(env) { seen << env["HTTP_COOKIE"] && [200, {"Set-Cookie" => "a=1", "set-cookie" => "b=2"}, []] }
    answer = [OWN_HOST, BASE_HOST].map do |host|
      AllowedHosts::UseConfiguredAddress.new(app).call("action_dispatch.authorized_host" => host, "HTTP_COOKIE" => "session")[1]
    end
    assert_equal [nil, "session"], seen
    assert_empty answer[0].keys.grep(/cookie/i)
    assert_equal 2, answer[1].keys.grep(/cookie/i).size
  end

  test "one team's image and click don't open on another team's host" do
    host_for(@acme)
    click = "/track/c/#{delivery_for(campaign_for(@acme), person(@acme)).signed_click_token(url: "https://shop.example/a")}"
    image = image_path(@acme)
    disk = open_disk_link(@acme, "acme-post.example.net")

    {"acme-post.example.net" => [:found, :found, :success], BASE_HOST => [:found, :found, :success], OWN_HOST => [:not_found] * 3}.each do |host, expected|
      [click, image, disk].zip(expected) do |path, status|
        ask :get, path, host
        assert_response status, "#{path} on #{host}"
      end
    end
    assert_equal 2, Delivery.last.click_count
  end

  test "unsubscribing works on any team's host, and an open always gets its picture" do
    host_for(@acme)
    subscriber = person(@acme)
    delivery = delivery_for(campaign_for(@acme), subscriber)
    ask :post, "/unsubscribe/#{subscriber.to_sgid(for: "unsubscribe")}", OWN_HOST
    assert_response :success
    refute subscriber.reload.subscribed

    ask :get, "/track/o/#{delivery.tracking_token}.gif", OWN_HOST
    assert_equal "image/gif", response.media_type
    assert delivery.reload.opened_at
  end

  # The old release, still answering during a deploy, saves a host without
  # adding it to the list.
  test "a team's current link host opens even when the list doesn't have it" do
    @acme.create_ses_configuration!(region: "us-east-1").update_columns(unsubscribe_host: "news.acme.example")
    image = image_path(@acme)
    ask :get, image, "news.acme.example"
    assert_response :found
    ask :get, image, OWN_HOST
    assert_response :not_found
  end

  test "a host in the list is only for the teams it has there" do
    third = create(:team, name: "Third")
    third.create_ses_configuration!(region: "us-east-1")
    @acme.create_ses_configuration!(region: "us-east-1")
    Team::SesConfiguration.where(team: [@acme, third]).update_all(["unsubscribe_host = ?", OWN_HOST])
    # From before a host had one team.
    LinkHost.create!(team: @acme, host: OWN_HOST, duplicate: true)

    {@brand => :found, @acme => :found, third => :not_found}.each do |team, status|
      ask :get, image_path(team), OWN_HOST
      assert_response status, team.name
    end
    ask :post, unsubscribe_link(@acme), OWN_HOST
    assert_response :success
    assert_equal 0, @acme.subscribers.subscribed.count
  end

  test "a host opens however it was written in the email" do
    @brand.ses_configuration.update_columns(status: "verified")
    Team::SesConfiguration.where(team: @brand).update_all(["unsubscribe_host = ?", "Email.Brand.example."])
    assert_equal "Email.Brand.example.", host_for(Team.find(@brand.id)), "saved like that by an older release"
    [host_for(Team.find(@brand.id)), OWN_HOST].each do |host|
      ask :get, image_path(@brand), host
      assert_response :found, host
    end
    LinkHost.delete_all
    ask :get, image_path(@brand), "EMAIL.brand.example."
    assert_response :found, "not in the list yet"
  end

  test "a host whose row lost its team still opens for the one team that has it in its settings" do
    host_for(@brand)
    links = [unsubscribe_link(@brand), image_path(@brand)]
    LinkHost.where(host: OWN_HOST).update_all(team_id: nil)
    orphan = image_path(@brand)
    EmailImage.last.update!(team: nil)

    [*links, orphan].each { |path| assert_operator 400, :>, status_of(path) }
    assert_equal 404, status_of(image_path(@acme)), "not for any other team"

    # Two teams that say so are one too many.
    @acme.create_ses_configuration!(region: "us-east-1").update_columns(unsubscribe_host: OWN_HOST)
    assert_equal 404, status_of(links.last)

    # A team in the list is all that counts.
    LinkHost.create!(team: @acme, host: OWN_HOST, duplicate: true)
    @acme.ses_configuration.update_columns(unsubscribe_host: "")
    assert_equal 404, status_of(links.last)
  end

  test "a deleted team's links keep opening on a host that has gone to another team" do
    links = [unsubscribe_link(@brand), image_path(@brand)]
    @brand.destroy!
    @acme.create_ses_configuration!(region: "us-east-1", pending_unsubscribe_host: OWN_HOST)
    assert_equal "acme-post.example.net", host_for(Team.find(@acme.id))
    ask :get, image_path(@acme), OWN_HOST
    assert_response :not_found, "not before the proof"

    assert @acme.ses_configuration.prove_link_host(OWN_HOST)
    assert_equal OWN_HOST, host_for(Team.find(@acme.id))
    ask :get, image_path(@acme), OWN_HOST
    assert_response :found
    ask :get, links.first, OWN_HOST
    assert_response :success
    ask :get, links.last, OWN_HOST
    assert_response :found
  end

  test "a name under the domain can't be typed, and doesn't become a pending host" do
    @acme.create_ses_configuration!(region: "us-east-1")
    [host_for(@acme), "new.example.net", BASE_HOST].each do |host|
      config = Team::SesConfiguration.find_by!(team: @acme)
      refute config.update(link_host: host), host
      assert_match(/Use a host on a domain of your own/, config.errors[:unsubscribe_host].sole)
    end
  end

  test "an email uses the host that is proven while another waits" do
    @brand.ses_configuration.update!(link_host: "news.brand.example")
    campaign = campaign_for(@brand)
    subscriber = person(@brand)
    html = CampaignRenderer.new(campaign: campaign, subscriber: subscriber, delivery: delivery_for(campaign, subscriber)).call.html
    assert_includes html, "https://#{OWN_HOST}/unsubscribe/"
    refute_includes html, "news.brand.example"
  end

  test "a host of only dots is nobody's" do
    @acme.create_ses_configuration!(region: "us-east-1", unsubscribe_host: "")
    %w[. .. ...].each do |host|
      ask :get, image_path(@acme), host
      assert_response :not_found
      assert_equal "Not Found\n", response.body
    end
  end

  test "only email images open from the server's disk, and an SVG is a download" do
    host_for(@acme)
    page = ActiveStorage::Blob.create_and_upload!(io: StringIO.new("<h1>hi</h1>"), filename: "a.html", content_type: "text/html", identify: false)
    ActiveStorage::Current.set(url_options: {host: BASE_HOST, protocol: "https"}) { @other = URI(page.url).request_uri }
    ask :get, @other, "acme-post.example.net"
    assert_response :not_found
    ask :get, @other, BASE_HOST
    assert_response :success

    svg = @acme.email_images.new(content_type: "image/svg+xml", byte_size: 1, original_filename: "a.svg")
    svg.file.attach(io: StringIO.new(%(<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>)), filename: "a.svg", content_type: "image/svg+xml")
    svg.save!
    ask :get, URI(svg.public_url).path, "acme-post.example.net"
    ask :get, URI(response.location).request_uri, "acme-post.example.net"
    assert_response :success
    assert_equal "application/octet-stream", response.media_type
    assert_match(/\Aattachment/, response.headers["content-disposition"])
  end

  test "a team can't take the app's host or a name under the domain as its own" do
    host_for(@acme)
    config = @brand.ses_configuration
    [BASE_HOST, "POST.acme.example", "alias.acme.example", "example.net", "new.example.net", "acme-post.example.net", "a.b.EXAMPLE.net."].each do |host|
      config.unsubscribe_host = host
      refute config.valid?, host
      assert_match(/Use a host on a domain of your own/, config.errors[:unsubscribe_host].sole)
    end

    # Also after the domain has changed or the setting is gone.
    set("CUSTOMER_DOMAIN" => nil)
    config.unsubscribe_host = "acme-post.example.net"
    refute config.valid?
    config.unsubscribe_host = "example.net.brand.example"
    assert config.valid?

    # A host from before this rule doesn't stop other changes.
    config.update_columns(unsubscribe_host: BASE_HOST)
    assert config.reload.update(region: "us-west-2")
  end

  test "values that can't work stop the boot and aren't repeated" do
    AllowedHosts.validate!
    ["https://s3cret.example", "s3cret", "*.s3cret.example", "s3cret.example/", "s3cret.example:443", "s3cret..example", ".s3cret.example", "s3cret.example.",
      "-s3cret.example", "s3cret_.example", "10.0.0.1", " s3cret.example", "s3cret.example,b.example",
      "acme.example", "post.acme.example", "a.post.acme.example", "www.acme.example", "alias.acme.example", "x.second.acme.example"].each do |value|
      set("CUSTOMER_DOMAIN" => value)
      error = assert_raises(AllowedHosts::InvalidSetting, value) { AllowedHosts.validate! }
      assert_match(/\ACUSTOMER_DOMAIN must be a domain/, error.message, value)
      refute_match(/s3cret/, error.message)
    end

    set("CUSTOMER_DOMAIN" => "example.net", "CUSTOMER_DOMAIN_RESERVED" => "shop,s3cret.example")
    error = assert_raises(AllowedHosts::InvalidSetting) { AllowedHosts.validate! }
    assert_match(/\ACUSTOMER_DOMAIN_RESERVED must/, error.message)
    refute_match(/s3cret/, error.message)

    set("ALLOWED_HOSTS" => nil, "CUSTOMER_DOMAIN_RESERVED" => nil)
    assert_equal "CUSTOMER_DOMAIN needs ALLOWED_HOSTS to be set too", assert_raises(AllowedHosts::InvalidSetting) { AllowedHosts.validate! }.message
  end

  test "a boot with a domain it can't use fails" do
    out, status = run_script(SETTINGS.merge("CUSTOMER_DOMAIN" => "acme.example"), "puts 1")
    refute status.success?
    assert_includes out, "CUSTOMER_DOMAIN must be a domain of its own"
  end

  test "without ALLOWED_HOSTS nothing is asked, added or refused" do
    set("ALLOWED_HOSTS" => nil, "CUSTOMER_DOMAIN" => nil)
    image = image_path(@acme)
    queries = capture_sql { ask :get, image, OWN_HOST }
    assert_response :found
    assert_empty queries.grep(/link_hosts/)
    assert_nil response.headers["content-security-policy"]
    ask :get, unsubscribe_link(@brand), OWN_HOST
    assert response.headers["set-cookie"]
  end

  private

  def status_of(path)
    ask :get, path, OWN_HOST
    response.status
  end

  def host_for(team, **) = UnsubscribeUrlHelper.host_for(team: team, **)

  def person(team) = team.subscribers.create!(email: "u#{SecureRandom.hex(3)}@example.com", external_id: SecureRandom.hex(3), subscribed: true)

  def unsubscribe_link(team) = "/unsubscribe/#{person(team).to_sgid(for: "unsubscribe")}"

  def campaign_for(team)
    template = team.email_templates.create!(name: "T", mjml_body: "<mjml><mj-body><mj-section><mj-column><mj-text>{{body}}</mj-text></mj-column></mj-section></mj-body></mjml>")
    team.campaigns.create!(subject: "Hi", body_markdown: "[Shop](https://shop.example/a) {{unsubscribe_url}}", email_template: template)
  end

  def delivery_for(campaign, subscriber) = campaign.deliveries.create!(subscriber: subscriber, status: "sent")

  def image_path(team)
    image = team.email_images.new(content_type: "image/png", byte_size: 123, original_filename: "test-logo.png")
    image.file.attach(io: file_fixture("test-logo.png").open, filename: "test-logo.png", content_type: "image/png")
    image.save!
    "/e/#{image.signed_id(purpose: EmailImage::SIGNED_ID_PURPOSE)}"
  end

  def open_disk_link(team, host)
    ask :get, image_path(team), host
    URI(response.location).request_uri
  end
end
