require "test_helper"
require "support/swaps_methods"

class ReadBrandJobTest < ActiveSupport::TestCase
  include SwapsMethods

  setup { @team = FactoryBot.create(:team) }

  def run_job(reading)
    read = false
    swapping(BrandFromWebsite, :new, ->(*) { read = true and Struct.new(:call).new({"name" => "Northlight"}) }) { ReadBrandJob.perform_now(reading) }
    read
  end

  test "reads a waiting website" do
    reading = @team.brand_readings.create!(website: "a.example")
    assert run_job(reading)
    assert_equal ["done", {"name" => "Northlight"}], [reading.reload.status, reading.result]
  end

  test "a reading the page already gave up on is not fetched" do
    reading = @team.brand_readings.create!(website: "a.example")
    travel(BrandReading::GIVE_UP_AFTER + 1.second) { refute run_job(reading) }
    assert_equal "waiting", reading.reload.status
  end
end
