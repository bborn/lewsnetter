require "test_helper"

class Team::SesConfigurationTest < ActiveSupport::TestCase
  setup do
    @team = create(:team)
    @config = @team.build_ses_configuration(region: "us-east-1", status: "unconfigured")
  end

  test "accepts a valid unsubscribe_host" do
    @config.unsubscribe_host = "email.example.com"
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "accepts a blank unsubscribe_host" do
    @config.unsubscribe_host = ""
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "accepts a nil unsubscribe_host" do
    @config.unsubscribe_host = nil
    assert @config.valid?, @config.errors.full_messages.to_sentence
  end

  test "rejects an unsubscribe_host with whitespace or punctuation" do
    @config.unsubscribe_host = "not a host!"
    refute @config.valid?
    assert_includes @config.errors.full_messages.to_sentence.downcase, "unsubscribe host"
  end

  test "rejects an unsubscribe_host longer than 253 characters" do
    @config.unsubscribe_host = ("a" * 254)
    refute @config.valid?
  end

  test "resolved_unsubscribe_host returns the configured host when present" do
    @config.unsubscribe_host = "email.example.com"
    assert_equal "email.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  test "resolved_unsubscribe_host falls back to default when blank" do
    @config.unsubscribe_host = ""
    assert_equal "app.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  test "resolved_unsubscribe_host falls back to default when nil" do
    @config.unsubscribe_host = nil
    assert_equal "app.example.com",
      @config.resolved_unsubscribe_host(default: "app.example.com")
  end

  HOST = "email.brand.example"
  TAKEN = "is another team's link host. Use another one, or contact support if this one is yours"

  test "a link host belongs to the first team that saves it, however it is written" do
    first = config_with("Email.Brand.example.")
    assert_equal HOST, first.reload.unsubscribe_host

    [HOST, "EMAIL.Brand.Example", "#{HOST}.", "#{HOST}..", " #{HOST} ", "#{HOST}. "].each do |host|
      @config.unsubscribe_host = host
      refute @config.valid?, host
      assert_equal [TAKEN], @config.errors[:unsubscribe_host]
      refute @config.save, host
    end
    first.team.destroy!
    refute @config.valid?, "a deleted team's host"
    refute @config.save
    assert_equal [[nil, HOST]], LinkHost.pluck(:team_id, :host)
    assert @config.update(unsubscribe_host: "news.brand.example")
  end

  test "a team can go back to a host it had" do
    config = config_with(HOST)
    ["news.brand.example", HOST, "", HOST].each { |host| assert config.update(unsubscribe_host: host), host }
    assert_equal [HOST, "news.brand.example"], LinkHost.order(:id).pluck(:host)
    @config.unsubscribe_host = "news.brand.example"
    refute @config.save, "not the current one, and still that team's"
  end

  test "only dots or spaces is no host" do
    [".", " .. ", "  "].each { |nothing| assert @config.update(unsubscribe_host: nothing) }
    assert_equal "", @config.reload.unsubscribe_host
    assert_equal 0, LinkHost.count
  end

  test "an old value that is another team's doesn't stop other settings" do
    config_with(HOST)
    @config.save!
    ["Email.Brand.example.", HOST].each do |old|
      Team::SesConfiguration.where(id: @config.id).update_all(["unsubscribe_host = ?", old])
      config = Team::SesConfiguration.find(@config.id)
      # The form sends the host along.
      assert config.update(region: "us-west-2", unsubscribe_host: old), old
      assert_equal HOST, config.reload.unsubscribe_host
    end
    assert_equal 1, LinkHost.count

    LinkHost.create!(team: @team, host: HOST, duplicate: true)
    config = Team::SesConfiguration.find(@config.id)
    assert config.update(unsubscribe_host: "news.brand.example")
    assert config.update(unsubscribe_host: HOST), "it has a row of its own"
  end

  test "two saves at once: the second fails the normal way" do
    @config.save!
    other = create(:team)
    {save: false, update: false, save!: ActiveRecord::RecordNotSaved, update!: ActiveRecord::RecordNotSaved}.each do |method, result|
      config = Team::SesConfiguration.find(@config.id)
      other_save_first(other)
      change = {unsubscribe_host: HOST, region: "us-west-2"}
      config.assign_attributes(change) if method.start_with?("save")
      call = -> { method.start_with?("save") ? config.public_send(method) : config.public_send(method, change) }
      result ? assert_raises(result, &call) : assert_equal(false, call.call)

      assert_equal [TAKEN], config.errors[:unsubscribe_host], method
      assert_equal HOST, config.unsubscribe_host, "what was typed stays"
      assert_equal [nil, "us-east-1"], config.reload.values_at(:unsubscribe_host, :region)
      assert_empty LinkHost.where(team: @team)
    end

    other_save_first(other)
    assert_raises(ActiveRecord::RecordInvalid) { create(:team).create_ses_configuration!(region: "us-east-1", unsubscribe_host: HOST) }
    assert_equal 1, Team::SesConfiguration.count
  end

  test "a save that fails leaves no row behind" do
    @config.save!
    @config.define_singleton_method(:_update_record) { |*| raise ActiveRecord::StatementInvalid, "full" }
    assert_raises(ActiveRecord::StatementInvalid) { @config.class.transaction(requires_new: true) { @config.update(unsubscribe_host: HOST) } }
    assert_equal 0, LinkHost.count
  end

  private

  def config_with(host) = create(:team).create_ses_configuration!(region: "us-east-1", unsubscribe_host: host)

  # The other team saves it after we looked for it, right before our own row.
  def other_save_first(team)
    LinkHost.delete_all
    LinkHost.define_singleton_method(:create!) do |*args, **attributes|
      singleton_class.remove_method(:create!)
      LinkHost.create!(team: team, host: attributes[:host])
      create!(*args, **attributes)
    end
  end
end
