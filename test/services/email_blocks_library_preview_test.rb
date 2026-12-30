require "test_helper"
require "support/swaps_methods"

# The gallery's previews are kept on disk, where nothing clears old ones.
class EmailBlocksLibraryPreviewTest < ActiveSupport::TestCase
  include SwapsMethods

  test "a new look replaces the kept preview, and teams don't share one" do
    team, other = create(:team), create(:team)
    template = EmailBlocks::Library.find("festival")
    kit = team.create_brand_kit!(look: {})

    with_files do |folder|
      previews = %w[#b91c1c #1d4ed8 #15803d].map do |color|
        kit.update!(look: {"colors" => {"primary" => color, "accent" => color}})
        team.reload
        EmailBlocks::Library.preview(template, team).tap do |html|
          assert_includes html.downcase, color
          assert_equal 1, files(folder).size
        end
      end
      assert_equal 3, previews.uniq.size

      swapping(EmailBlocks::Compiler, :call, ->(*, **) { flunk "made again" }) do
        assert_equal previews.last, EmailBlocks::Library.preview(template, team)
      end
      EmailBlocks::Library.preview(template, other)
      assert_equal 2, files(folder).size
      assert_equal previews.last, EmailBlocks::Library.preview(template, team)
    end
  end

  private

  # As in production.
  def with_files
    Dir.mktmpdir do |folder|
      store = ActiveSupport::Cache::FileStore.new(folder)
      swapping(Rails, :cache, -> { store }) { yield folder }
    end
  end

  def files(folder) = Dir.glob("#{folder}/**/*").select { File.file?(it) }
end
