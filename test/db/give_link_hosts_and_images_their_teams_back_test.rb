require "test_helper"
require Rails.root.join("db/migrate/20261230170000_give_link_hosts_and_images_their_teams_back").to_s

class GiveLinkHostsAndImagesTheirTeamsBackTest < ActiveSupport::TestCase
  HOST = "email.brand.example"
  PNG = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")

  setup do
    @brand, @other = create(:team), create(:team)
    @brand.create_ses_configuration!(region: "us-east-1", unsubscribe_host: HOST)
  end

  test "a host goes back to the team that has it in its settings, once" do
    lose_teams
    output = 2.times.map { migrate }
    assert_equal [[HOST, @brand.id, false]], hosts
    assert_match(/1 link hosts and 0 images have their team again, 0 leftover rows removed/, output.first)
    assert_no_match(/have their team/, output.last)
    assert_no_match(/example/, output.first, "hosts stay out of the deploy log")
  end

  test "a host with none or two in the settings, or with another team by now, stays" do
    lose_teams
    @brand.ses_configuration.update_columns(unsubscribe_host: "")
    before = hosts
    migrate
    assert_equal before, hosts

    [@brand, @other].each { |team| (team.ses_configuration || team.create_ses_configuration!(region: "us-east-1")).update_columns(unsubscribe_host: HOST) }
    migrate
    assert_equal before, hosts

    LinkHost.create!(team: @other, host: HOST, duplicate: true)
    before = hosts
    migrate
    assert_equal before, hosts
  end

  test "a host that was given back by hand loses its extra row" do
    lose_teams
    assert LinkHost.remember(@brand.id, HOST, proven: true)
    assert_equal 2, hosts.size
    migrate
    assert_equal [[HOST, @brand.id, false]], hosts
  end

  test "an image goes back to the one team that uses it" do
    images = {}
    images[:blocks] = image { |url| campaign(@brand, body_markdown: "Hi").update_columns(body_blocks: {"blocks" => [{"type" => "image", "props" => {"src" => url}}]}) }
    images[:markdown] = image { |url| campaign(@brand, body_markdown: "![A](#{url})") }
    images[:twice] = image { |url| 2.times { campaign(@brand, body_mjml: %(<mj-image src="#{url}?v=1" />)) } }
    images[:template] = image { |url| @other.email_templates.create!(name: "T", mjml_body: %(<mj-image src='#{url}' />)) }
    images[:logo] = image { |url| @other.create_brand_kit!(name: "O", logo_url: url) }
    images[:step] = image { |url| @brand.sequences.create!(name: "S", trigger_event_name: "joined").steps.create!(subject: "Hi", body_markdown: "![A](#{url})") }
    unknown = [image, image { |url| [@brand, @other].each { campaign(it, body_markdown: "![A](#{url})") } }]
    campaign(@other, body_markdown: "https://#{HOST}/e/not-a-token https://#{HOST}/e/")
    lose_teams

    assert_match(/6 images/, migrate)
    assert_equal({blocks: @brand, markdown: @brand, twice: @brand, template: @other, logo: @other, step: @brand}, images.transform_values { it.reload.team })
    assert_equal [nil, nil], unknown.map { it.reload.team_id }
    # Those two may be in sent emails, and still have to open.
    assert_equal [[HOST, @brand.id, false], [HOST, nil, true]], hosts
    before = [hosts, EmailImage.order(:id).pluck(:id, :team_id)]
    migrate
    assert_equal before, [hosts, EmailImage.order(:id).pluck(:id, :team_id)]
  end

  test "an image of a deleted team doesn't go to another one" do
    image.update!(team: @other)
    deleted = image { |url| campaign(@other, body_markdown: "![A](#{url})") }
    deleted.update!(team: nil)
    migrate
    assert_nil deleted.reload.team_id
  end

  test "the only team gets every image made since it is there" do
    old, new = image, image
    old.update!(created_at: 1.year.ago)
    @other.destroy!
    lose_teams
    migrate
    assert_equal [nil, @brand.id], [old, new].map { it.reload.team_id }
  end

  private

  def migrate = capture_io { GiveLinkHostsAndImagesTheirTeamsBack.new.migrate(:up) }.first

  # What the upgrade did.
  def lose_teams = [LinkHost, EmailImage].each { it.update_all(team_id: nil) }

  def hosts = LinkHost.order(:id).pluck(:host, :team_id, :duplicate)

  def campaign(team, **attributes) = team.campaigns.create!(subject: "Hi", **attributes)

  def image
    image = @brand.email_images.new(content_type: "image/png")
    image.file.attach(io: StringIO.new(PNG), filename: "a.png", content_type: "image/png")
    image.save!
    yield image.public_url if block_given?
    image
  end
end
