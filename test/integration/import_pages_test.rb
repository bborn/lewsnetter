require "test_helper"

# What the import pages say about who came in as not subscribed.
class ImportPagesTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  def upload(csv)
    post account_team_subscribers_imports_url(@team),
      params: {subscribers_import: {csv: Rack::Test::UploadedFile.new(StringIO.new(csv), "text/csv", original_filename: "people.csv")}}
    follow_redirect!
    assert_response :ok
  end

  test "the upload page says what is understood, and that nobody who left comes back" do
    get new_account_team_subscribers_import_url(@team)
    assert_select "[data-note=other-tools]", /Mailchimp, Kit, Flodesk and Substack.*keep their names.*stays off your list, whatever the file says/m
  end

  test "the result says how many aren't subscribed, and which statuses it didn't know" do
    upload("email,status\na@example.com,active\nb@example.com,<b>paused</b>\nc@example.com,\nd@example.com,unsubscribed\n")
    assert_select "[data-note=not-subscribed]", /3\s+are not subscribed.*You can, on the subscriber's own page/m
    assert_select "[data-note=unknown-statuses]", /"<b>paused<\/b>" \(1\) and empty \(1\)/
    assert_select "[data-note=unknown-statuses] b", 0
  end

  test "neither is there when everybody is subscribed" do
    upload("email\na@example.com\n")
    assert_select "[data-note=not-subscribed], [data-note=unknown-statuses]", 0
  end

  test "the result says why nothing was imported" do
    upload("email,State\na@example.com,Bavaria\n")
    assert_select "p", /the column "state" has no status we know \(Bavaria\)/
    assert_equal 0, @team.subscribers.count
  end
end
