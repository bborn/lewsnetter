require "test_helper"
require "support/swaps_methods"

class Account::BrandReadingsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper
  include SwapsMethods

  setup do
    @adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    Rails.cache.clear
    @user = FactoryBot.create(:onboarded_user)
    sign_in @user
    @team = @user.current_team
    @team.update!(email_builder_enabled: true)
  end

  teardown { ActiveJob::Base.queue_adapter = @adapter }

  def start(website = "a.example", team: @team) = post(account_team_brand_readings_url(team), params: {website: website}, as: :json)

  # Runs the job with this in place of the web.
  def finish(answer)
    fake = Object.new
    fake.define_singleton_method(:call) { answer.respond_to?(:call) ? answer.call : answer }
    swapping(BrandFromWebsite, :new, ->(*) { fake }) { perform_enqueued_jobs }
  end

  test "a reading runs in the background and its page asks for the answer" do
    swapping(BrandFromWebsite, :new, ->(*) { raise "read during the request" }) { start }
    assert_response :accepted
    url = response.parsed_body["url"]
    assert_equal "https://a.example", @team.brand_readings.sole.website

    get url
    assert_equal "waiting", response.parsed_body["status"]
    finish({"name" => "Northlight"})
    get url
    assert_equal({"status" => "done", "result" => {"name" => "Northlight"}}, response.parsed_body)
  end

  test "every way to fail gives the same words, and none of what happened" do
    answers = [nil, -> { raise PublicFetch::Unreachable }, -> { raise Errno::ECONNREFUSED, "10.0.0.5:80" }].map do |answer|
      start
      url = response.parsed_body["url"]
      begin
        finish(answer)
      rescue Errno::ECONNREFUSED
        nil # reported, like any job that breaks
      end
      get url
      response.parsed_body
    end
    assert_equal 1, answers.uniq.size
    assert_equal %w[error status], answers.first.keys.sort
    refute_match(/10\.0|refused|Errno/i, answers.first["error"])
  end

  test "a reading that was lost is over after a while" do
    start
    url = response.parsed_body["url"]
    travel(BrandReading::GIVE_UP_AFTER + 1.second) { get url }
    assert_equal "failed", response.parsed_body["status"]
  end

  test "what isn't a website is refused before anything runs" do
    ["", " ", "nonsense", "file:///etc/passwd", "javascript:alert(1)", "ftp://a.example", "x" * 600].each do |website|
      assert_no_enqueued_jobs { start(website) }
      assert_response :unprocessable_entity, website
    end
    assert_empty @team.brand_readings
  end

  test "a team keeps only its latest reading" do
    2.times { start }
    assert_equal 1, @team.brand_readings.count
  end

  test "a team can only read so many websites an hour, whoever asks" do
    Account::BrandReadingsController::LIMIT.times do
      start
      assert_response :accepted
    end
    before = enqueued_jobs.size
    start
    assert_response :too_many_requests
    assert_equal before, enqueued_jobs.size
    get account_team_brand_reading_url(@team, @team.brand_readings.sole.id)
    assert_response :success
  end

  test "another team's readings can't be started or seen, and neither can ours without the switch or the right" do
    other = FactoryBot.create(:onboarded_user).current_team
    other.update!(email_builder_enabled: true)
    theirs = other.brand_readings.create!(website: "secret.example", status: "done", result: {name: "Secret"})
    refused = ->(team, reading, codes) do
      [-> { start(team: team) }, -> { get account_team_brand_reading_url(team, reading) }].each do |request|
        sign_in @user
        before = enqueued_jobs.size
        request.call
        assert_equal before, enqueued_jobs.size
        assert_includes codes, response.status
      end
    end

    refused.call(other, theirs.id, [404])
    sign_in @user
    get account_team_brand_reading_url(@team, theirs.id)
    assert_response :not_found

    ours = @team.brand_readings.create!(website: "a.example")
    @team.update!(email_builder_enabled: false)
    refused.call(@team, ours.id, [404])
    @team.update!(email_builder_enabled: true)
    FactoryBot.create(:membership, team: @team, user: FactoryBot.create(:onboarded_user), role_ids: ["admin"])
    @team.memberships.find_by!(user: @user).update!(role_ids: [])
    # A real request loads the person again. This object remembers the old rights.
    @user = User.find(@user.id)
    refused.call(@team, ours.id, [302, 406])
  end
end
