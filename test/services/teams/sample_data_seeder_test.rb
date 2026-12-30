require "test_helper"
require "support/swaps_methods"

class Teams::SampleDataSeederTest < ActiveSupport::TestCase
  include SwapsMethods

  setup { @team = create(:team) }

  def seed
    was = ENV["LEWSNETTER_SKIP_SEEDING"]
    ENV["LEWSNETTER_SKIP_SEEDING"] = "false"
    Teams::SampleDataSeeder.call(@team)
    @team.reload.campaigns.sole
  ensure
    ENV["LEWSNETTER_SKIP_SEEDING"] = was
  end

  test "a team gets a sample made of blocks, with only its address to add" do
    sample = seed
    assert_equal %w[logo heading text footer], sample.body_blocks["blocks"].pluck("type")
    html = CampaignRenderer.new(campaign: sample, subscriber: @team.subscribers.first).call.html
    assert_includes html, "Welcome, Alice"
    assert_equal 5, @team.subscribers.count
  end

  test "a team without it gets the Markdown one, and so does one whose sample can't be checked" do
    @team.update!(email_builder_enabled: false)
    assert_match "sample campaign", seed.body_markdown

    @team = create(:team)
    swapping(EmailBlocks::Compiler, :call, ->(*, **) { raise EmailBlocks::Worker::Unavailable, "down" }) do
      sample = seed
      refute sample.body_blocks?
      assert_match "sample campaign", sample.body_markdown
    end
  end
end
