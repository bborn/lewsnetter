require "test_helper"
require "support/fake_ses"

# The exports of other email tools, and who may be emailed after an import.
# Everybody in the files is made up.
#
# The header lines of Mailchimp are from github.com/TryGhost/migrate,
# packages/mg-mailchimp-members/src/test/fixtures (the columns are also listed
# on mailchimp.com/help/view-export-contacts), and those of Substack from
# packages/mg-substack-members-csv/src/test/fixtures.
#
# Kit and Flodesk don't publish theirs. Kit's two are put together from
# help.kit.com/en/articles/2502489, which describes the columns, and an
# importer that calls the status "State". Flodesk's two are from what the
# guides of two other tools say about its file.
class ImportOtherToolsTest < ActiveSupport::TestCase
  include FakeSes
  include ActiveJob::TestHelper

  setup do
    @team = create(:team)
  end

  def import(csv, filename = "people.csv")
    import = @team.subscriber_imports.new
    import.csv.attach(io: StringIO.new(csv), filename: filename, content_type: "text/csv")
    import.save!
    ImportSubscribersJob.perform_now(import.id)
    import.reload
  end

  def import_file(name, filename = name) = import(file_fixture("imports/#{name}").read, filename)

  def person(name) = @team.subscribers.find_by_email("#{name}@example.com")

  # Who is in the team, and whether they get campaigns.
  def list = @team.subscribers.reload.to_h { [it.email.split("@").first, it[:subscribed]] }

  def suppressed = @team.suppressions.reload.pluck(:email, :reason, :source).sort

  test "Mailchimp, subscribed" do
    result = import_file("mailchimp_subscribed.csv", "subscribed_members_export_0a1b2c.csv")
    assert_equal ["completed", 2, 0, 0, {}], result.values_at(:status, :created_count, :error_count, :not_subscribed_count, :unknown_statuses)
    assert_equal({"ann" => true, "ben" => true}, list)
    assert_equal ["Ann Lee", ["One", "Two, too"]], [person("ann").name, person("ann").tags]
    assert_equal ["Ann", "Lee", "Acme Post"], person("ann").custom_attributes.values_at("first_name", "last_name", "company")
    assert_equal ["Ben", []], [person("ben").name, person("ben").tags]
  end

  test "Mailchimp, unsubscribed, with or without its own name" do
    %w[unsubscribed_members_export_0a1b2c.csv renamed.csv].each do |filename|
      @team.subscribers.destroy_all
      result = import_file("mailchimp_unsubscribed.csv", filename)
      assert_equal [false, Time.utc(2024, 3, 4, 5, 6, 7), "Cat Moe", ["One"]], [person("cat")[:subscribed], person("cat").unsubscribed_at, person("cat").name, person("cat").tags]
      assert_equal 1, result.not_subscribed_count
      assert_empty suppressed
    end
  end

  test "Mailchimp, cleaned" do
    import_file("mailchimp_cleaned.csv", "renamed.csv")
    assert_equal [false, Time.utc(2024, 5, 6, 7, 8, 9)], [person("dan")[:subscribed], person("dan").bounced_at]
    assert_equal [["dan@example.com", "hard_bounce", "import"]], suppressed
  end

  test "Mailchimp, non-subscribed: only the name of the file says so" do
    %w[nonsubscribed_members_export_0a1b2c.csv Non-Subscribed\ (1).csv].each do |filename|
      @team.subscribers.destroy_all
      @team.subscribers.create!(email: "ben@example.com")
      import_file("mailchimp_subscribed.csv", filename)
      assert_equal({"ann" => false, "ben" => true}, list, "someone who signed up here stays")
      assert_nil person("ann").unsubscribed_at
    end
  end

  test "a file of ours that someone called cleaned doesn't make everybody bounce" do
    import("email,name\nann@example.com,Ann\n", "cleaned list.csv")
    assert_equal({"ann" => true}, list)
    import_file("mailchimp_subscribed.csv", "cleaned_members_export_0a1b2c.csv")
    assert_equal({"ann" => false, "ben" => false}, list)
  end

  test "Substack, both forms" do
    %w[substack_paid.csv substack_stripe.csv].each do |file|
      @team.subscribers.destroy_all
      import_file(file)
      assert_equal({"ann" => true, "ben" => false}, list, file)
      assert person("ben").unsubscribed_at
      assert_equal Time.utc(2023), person("ann").created_at if file == "substack_paid.csv"
      assert_empty suppressed
    end
  end

  test "Kit, both forms" do
    %w[kit_status.csv kit_state.csv].each do |file|
      @team.subscribers.destroy_all
      @team.suppressions.destroy_all
      result = import_file(file)
      assert_equal({"ann" => true, "ben" => false, "cat" => false, "dan" => false, "eve" => false}, list, file)
      assert_equal [4, {}], result.values_at(:not_subscribed_count, :unknown_statuses)
      assert_equal ["Ann", %w[One Two]], [person("ann").name, person("ann").tags]
      assert_equal [nil, true, true, true], [person("ben").unsubscribed_at, person("cat").unsubscribed_at?, person("dan").bounced_at?, person("eve").complained_at?]
      assert_equal [["dan@example.com", "hard_bounce", "import"], ["eve@example.com", "complaint", "import"]], suppressed
    end
  end

  test "Flodesk, both forms" do
    import_file("flodesk_status.csv")
    assert_equal({"ann" => true, "cat" => false, "dan" => false, "eve" => false}, list)
    assert_equal ["Ann Lee", "Ann", "Lee"], [person("ann").name, *person("ann").custom_attributes.values_at("firstname", "lastname")]
    assert_equal %w[dan@example.com eve@example.com], suppressed.map(&:first)

    @team.subscribers.destroy_all
    import_file("flodesk_lists.csv")
    assert_equal [{"ann" => true}, "Ann", %w[One Two], "Readers"], [list, person("ann").name, person("ann").tags, person("ann").custom_attributes["list_name"]]
  end

  test "an unknown or empty status: new people aren't subscribed, and the ones we had stay" do
    @team.subscribers.create!(email: "ben@example.com")
    result = import("email,status\nann@example.com,active\nben@example.com,paused\ncat@example.com,paused\ndan@example.com,\n")
    assert_equal({"ann" => true, "ben" => true, "cat" => false, "dan" => false}, list)
    assert_equal [2, {"paused" => 2, "" => 1}], result.values_at(:not_subscribed_count, :unknown_statuses)
    assert_not person("ann").custom_attributes.key?("status")
  end

  test "a status column without any value: nobody new is subscribed" do
    result = import("email,status\nann@example.com,\nben@example.com,\n")
    assert_equal({"ann" => false, "ben" => false}, list)
    assert_equal({"" => 2}, result.unknown_statuses)
  end

  test "no doubtful status turns off someone we had" do
    ["pending", "unconfirmed", "non-subscribed", "inactive", "archived", "deleted", "blocked"].each do |status|
      @team.subscribers.destroy_all
      @team.subscribers.create!(email: "ann@example.com")
      result = import("email,status\nann@example.com,#{status}\nben@example.com,#{status}\n")
      assert_equal({"ann" => true, "ben" => false}, list, status)
      assert_empty result.unknown_statuses
    end
  end

  test "a status column about something else stops the import before anyone is changed" do
    @team.subscribers.create!(email: "ann@example.com", name: "Ann")
    {"Status" => %w[TX Texas], "State" => %w[TX NV Quebec AA Bavaria]}.each do |column, values|
      rows = values.map.with_index { |value, i| "#{%w[ann ben cat dan eve][i]}@example.com,Changed,#{value}\n" }
      [rows, rows.reverse].each do |order|
        result = import("email,name,#{column}\n#{order.join}")
        assert_equal ["failed", 0], result.values_at(:status, :processed)
        examples = result.notes[/\ANothing was imported: the column "#{column.downcase}" has no status we know \((.*?)\)/, 1].split(", ")
        assert_equal((column == "State") ? ["Bavaria"] : %w[TX Texas], examples.sort)
        assert_equal [{"ann" => true}, "Ann"], [list, person("ann").name]
      end
    end
  end

  test "State with nothing but states and provinces is an address" do
    [%w[TX NV], %w[tx on], ["California", "new york"], ["Québec", "QUEBEC", "Que\u0301bec"], ["D.C.", "Washington, D.C.", "District of Columbia"],
      %w[AA AE AP PR], ["Newfoundland and Labrador", "Newfoundland", "Yukon"], ["TX", "", "Puerto Rico"], ["", "BC"]].each do |values|
      @team.subscribers.reload.destroy_all
      result = import(["email,State", *values.map.with_index { |value, i| %(p#{i}@example.com,"#{value}") }].join("\n") + "\n")
      assert_equal ["completed", 0, {}], result.values_at(:status, :not_subscribed_count, :unknown_statuses), values.inspect
      values.each_with_index { |value, i| assert_equal [value.presence], person("p#{i}").custom_attributes.values_at("state") }
    end
  end

  test "states next to real statuses are statuses we don't know" do
    result = import("email,State\nann@example.com,active\nben@example.com,TX\ncat@example.com,cancelled\n")
    assert_equal({"ann" => true, "ben" => false, "cat" => false}, list)
    assert_equal({"TX" => 1}, result.unknown_statuses)
    assert_nil person("cat").unsubscribed_at, "it can be about a plan"
  end

  test "State as an address doesn't stop the name of the file from counting" do
    import("email,State\nann@example.com,TX\n", "unsubscribed.csv")
    assert_equal({"ann" => false}, list)
  end

  test "State is an address when it's empty, or when something else says who is subscribed" do
    import("email,State\nann@example.com,\n")
    import("email,subscribed,State\nben@example.com,true,California\n")
    import("email,status,State\ncat@example.com,active,Texas\n")
    assert_equal({"ann" => true, "ben" => true, "cat" => true}, list)
    assert_equal %w[California Texas], [person("ben"), person("cat")].map { it.custom_attributes["state"] }
  end

  test "cancelled is about a plan when the file also has a status we don't know" do
    @team.subscribers.create!(email: "ann@example.com")
    import("email,status\nann@example.com,cancelled\nben@example.com,cancelled\ncat@example.com,trial\ndan@example.com,active\n")
    assert_equal({"ann" => true, "ben" => false, "cat" => false, "dan" => true}, list)
    import("email,status\nann@example.com,Canceled\ndan@example.com,active\n")
    assert_equal false, person("ann")[:subscribed]
  end

  test "an import never brings back someone who left" do
    gone = {
      ann: {subscribed: false, unsubscribed_at: 1.year.ago.change(usec: 0)},
      ben: {subscribed: false, bounced_at: 1.year.ago.change(usec: 0)},
      cat: {subscribed: false, complained_at: 1.year.ago.change(usec: 0)},
      dan: {subscribed: false}
    }
    gone.each { |name, attributes| @team.subscribers.create!(email: "#{name}@example.com", **attributes) }
    Suppression.suppress(team: @team, email: "eve@example.com", reason: "manual")

    ["email,subscribed\n%s,true\n", "email,status\n%s,active\n", "email,external_id,subscribed\n%s,new-row,true\n"].each do |csv|
      [*gone.keys, :eve].each { |name| import(csv % "#{name.upcase}@example.com") }
      assert_not @team.subscribers.subscribed.exists?, csv
      gone.each { |name, attributes| assert_equal attributes, person(name).attributes.symbolize_keys.slice(*attributes.keys) }
      @team.subscribers.where(external_id: "new-row").destroy_all
    end
  end

  test "someone who left under one address isn't mailed at it through another row" do
    @team.subscribers.create!(email: "ann@example.com", subscribed: false, unsubscribed_at: 1.day.ago)
    @team.subscribers.create!(external_id: "7", email: "old@example.com")
    import("external_id,email\n7,ann@example.com\n")
    assert_equal [false, false], @team.subscribers.with_email("ann@example.com").pluck(:subscribed)

    @team.subscribers.create!(external_id: "8", email: "left@example.com", subscribed: false)
    import("external_id,email,subscribed\n8,fresh@example.com,true\n")
    assert_equal false, person("fresh")[:subscribed], "the same person with another address"
  end

  test "someone the file says has left is gone on every row with that address" do
    ["subscribed\n%s,false", "status\n%s,unsubscribed", "status\n%s,bounced", "status\n%s,spam", "email_disabled\n%s,true"].each do |csv|
      @team.subscribers.destroy_all
      other = create(:team).subscribers.create!(email: "ann@example.com")
      %w[1 2].each { |id| @team.subscribers.create!(external_id: id, email: "ann@example.com") }
      import("email,#{csv % "Ann@Example.com"}\n")
      assert_equal [false, false], @team.subscribers.reload.map { it[:subscribed] }, csv
      assert other.reload[:subscribed], "another team's"
    end
  end

  test "someone who is in the file twice is gone, in either order" do
    rows = ["ann@example.com,active", "ANN@example.com,unsubscribed"]
    [rows, rows.reverse].each do |order|
      @team.subscribers.destroy_all
      import("email,status\n#{order.join("\n")}\n")
      assert_equal({"ann" => false}, list)
    end
  end

  test "when two columns disagree, the one that says no wins" do
    import("email,status,subscribed,email_disabled\nann@example.com,unsubscribed,true,false\nben@example.com,active,false,false\ncat@example.com,active,true,true\ndan@example.com,active,true,false\n")
    assert_equal({"ann" => false, "ben" => false, "cat" => false, "dan" => true}, list)
  end

  test "the name of a file only counts when the file doesn't say it itself" do
    name = "subscribed and unsubscribed.csv"
    {"status" => %w[active unsubscribed], "State" => %w[active cancelled], "subscribed" => %w[true false], "email_disabled" => %w[false true]}.each do |column, (yes, no)|
      @team.subscribers.destroy_all
      @team.subscribers.create!(email: "ann@example.com")
      import("email,#{column}\nann@example.com,#{yes}\nben@example.com,#{yes}\ncat@example.com,#{no}\n", name)
      assert_equal({"ann" => true, "ben" => true, "cat" => false}, list, column)
    end
    import("email\ndan@example.com\n", name)
    import("email,State\neve@example.com,\n", name)
    assert_equal [false, false], [person("dan"), person("eve")].map { it[:subscribed] }
  end

  test "tags are added, and never replace what's there" do
    @team.subscribers.create!(email: "ann@example.com", tags: ["VIP", "One"])
    import(%(email,tags\nann@example.com,"One, Two"\n))
    assert_equal %w[VIP One Two], person("ann").tags
    import(%(email,tags\nann@example.com,\n))
    assert_equal %w[VIP One Two], person("ann").tags
    import(%(email,tags\nben@example.com,"""Say """"hi"""""", ""a, b"", 5"" screen, plain"\n))
    assert_equal ['Say "hi"', "a, b", '5" screen', "plain"], person("ben").tags
  end

  test "the names a column can have" do
    ["email", "Email Address", "E-mail", "SUBSCRIBER EMAIL", "\uFEFFEmail Address"].each_with_index do |heading, i|
      assert_equal 1, import("#{heading},Full Name\np#{i}@example.com,Pat Doe\n").created_count, heading
      assert_equal "Pat Doe", person("p#{i}").name
    end
    import("email,fname,surname\nann@example.com,Ann,Lee\n")
    import("email,name,first_name,last_name\nben@example.com,Benjamin L,Ben,Lee\ncat@example.com,,Cat,Moe\n")
    assert_equal ["Ann Lee", "Benjamin L", "Cat Moe"], %w[ann ben cat].map { person(it).name }
  end

  test "a file without an email or external_id column is refused at once" do
    result = import("Name,City\nAnn,Paris\nBen,Rome\n")
    assert_equal ["failed", 0, []], result.values_at(:status, :processed, :errors_log)
    assert_equal "Nothing was imported: there is no email column. The file has name, city.", result.notes
    assert_equal "failed", import("Name,City\n").status
    assert_equal "completed", import("external_id,email\n").status
  end

  test "importing the same file again keeps the first dates" do
    long_ago = 1.year.ago.change(usec: 0)
    @team.subscribers.create!(email: "ann@example.com", subscribed: false, unsubscribed_at: long_ago)
    @team.subscribers.create!(email: "ben@example.com", subscribed: false)
    @team.subscribers.create!(email: "cat@example.com", subscribed: false, bounced_at: long_ago)
    import("email,status\nann@example.com,unsubscribed\nben@example.com,unsubscribed\ncat@example.com,bounced\n")
    assert_equal long_ago, person("ann").unsubscribed_at
    assert_nil person("ben").unsubscribed_at, "nobody knows when, and it wasn't now"
    assert_equal long_ago, person("cat").bounced_at
    import("email,UNSUB_TIME\nann@example.com,2020-01-01\nben@example.com,2020-01-01\n")
    assert_equal [long_ago, Time.utc(2020)], [person("ann"), person("ben")].map(&:unsubscribed_at)
  end

  test "a date in the file that can't be right becomes now" do
    freeze_time do
      ["soon", "2999-01-01"].each_with_index do |date, i|
        import("email,UNSUB_TIME,CLEAN_TIME\np#{i}@example.com,#{date},\nq#{i}@example.com,,#{date}\n")
        assert_equal [Time.current, nil], [person("p#{i}").unsubscribed_at, person("p#{i}").bounced_at]
        assert_equal [Time.current, nil], [person("q#{i}").bounced_at, person("q#{i}").unsubscribed_at]
      end
    end
  end

  # ann has no date, ben unsubscribed, cat bounced, dan did both.
  COMBINED = ["ann@example.com,,,1,a1", "ben@example.com,2024-03-04 05:06:07,,2,a2", "cat@example.com,,2024-05-06 07:08:09,3,a3", "dan@example.com,2024-03-04,2024-05-06,4,a4"].freeze

  test "Mailchimp's files put together into one: each row counts by its own dates" do
    ["email,UNSUB_TIME,CLEAN_TIME,LEID,EUID", "email,UNSUB_TIME,CLEAN_TIME,one,two"].each do |headings|
      [COMBINED, COMBINED.reverse].each do |rows|
        ["people.csv", "subscribed and unsubscribed.csv", "unsubscribed and cleaned export.csv"].each do |filename|
          @team.subscribers.reload.destroy_all
          @team.suppressions.reload.destroy_all
          @team.subscribers.create!(email: "ann@example.com")
          result = import([headings, *rows].join("\n") + "\n", filename)
          assert_equal({"ann" => true, "ben" => false, "cat" => false, "dan" => false}, list, [headings, filename].inspect)
          assert_equal 3, result.not_subscribed_count
          assert_equal [Time.utc(2024, 3, 4, 5, 6, 7), nil], [person("ben").unsubscribed_at, person("ben").bounced_at]
          assert_equal [Time.utc(2024, 5, 6, 7, 8, 9), Time.utc(2024, 5, 6)], [person("cat"), person("dan")].map(&:bounced_at)
          assert_equal %w[cat@example.com dan@example.com], suppressed.map(&:first)
        end
      end
    end
    import("email,subscribed\n" + %w[ann ben cat dan].map { "#{it}@example.com,true\n" }.join)
    assert_equal({"ann" => true, "ben" => false, "cat" => false, "dan" => false}, list, "nobody comes back")
  end

  test "the two date columns are read together" do
    import("email,UNSUB_TIME,CLEAN_TIME,LEID,EUID\nann@example.com,,,1,a1\nben@example.com,2024-03-04,,2,a2\n")
    assert_equal({"ann" => true, "ben" => false}, list)
    import("email,UNSUB_TIME,CLEAN_TIME,LEID,EUID\ncat@example.com,,,1,a1\ndan@example.com,,2024-03-04,2,a2\n")
    assert_equal({"ann" => true, "ben" => false, "cat" => true, "dan" => false}, list)
    assert_equal [["dan@example.com", "hard_bounce", "import"]], suppressed
  end

  test "date columns without any date only count in a real Mailchimp file" do
    import("email,UNSUB_TIME,CLEAN_TIME\nann@example.com,,\n")
    import("email,UNSUB_TIME,LEID,EUID\nben@example.com,,1,a1\n")
    import("email,CLEAN_TIME,LEID,EUID\ncat@example.com,,1,a1\n")
    assert_equal({"ann" => true, "ben" => false, "cat" => false}, list)
    assert_equal [true, true], [person("ben").unsubscribed_at?, person("cat").bounced_at?]
    import("email,UNSUB_TIME\ndan@example.com,\n", "unsubscribed.csv")
    assert_equal false, person("dan")[:subscribed], "the name of the file still counts"
  end

  test "Mailchimp's own name for who was cleaned counts for a row without a date" do
    name = "cleaned_members_export_0a1b2c.csv"
    rows = ["ann@example.com,,1,a1,", "ben@example.com,2024-03-04,2,a2,active"]
    import("email,CLEAN_TIME,LEID,EUID\n#{rows.map { it[/.*(?=,)/] }.join("\n")}\n", name)
    assert_equal({"ann" => false, "ben" => false}, list)
    assert_equal [true, Time.utc(2024, 3, 4)], [person("ann").bounced_at?, person("ben").bounced_at]
    assert_equal %w[ann@example.com ben@example.com], suppressed.map(&:first)

    {"email,CLEAN_TIME,one,two,company" => name, "email,CLEAN_TIME,LEID,EUID,company" => "cleaned list export.csv", "email,CLEAN_TIME,LEID,EUID,subscribed" => name}.each do |headings, filename|
      @team.subscribers.reload.destroy_all
      @team.suppressions.reload.destroy_all
      import("#{headings}\n#{rows.first}#{"true" if headings.end_with?("subscribed")}\n#{rows.last.sub("active", "true")}\n", filename)
      assert_equal({"ann" => true, "ben" => false}, list, [headings, filename].inspect)
    end
  end

  test "Mailchimp's own name for who unsubscribed counts for a row without a date" do
    import("email,UNSUB_TIME,LEID,EUID\nann@example.com,,1,a1\nben@example.com,2024-03-04,2,a2\n", "unsubscribed_members_export_0a1b2c.csv")
    assert_equal({"ann" => false, "ben" => false}, list)
    import("email,status,UNSUB_TIME\ncat@example.com,active,\ndan@example.com,active,2024-03-04\n", "unsubscribed_members_export_0a1b2c.csv")
    assert_equal [true, false], [person("cat")[:subscribed], person("dan")[:subscribed]], "a status column beats the name, and a date beats active"
  end

  test "a send skips someone who bounced in the other tool" do
    ses
    @team = @user.current_team
    import("email,status\na@example.com,bounced\nb@example.com,active\n")
    @a.reload.update!(subscribed: true)
    perform_enqueued_jobs { campaign.send_now! }
    assert_equal %w[b@example.com c@example.com], @calls.map { it.to_s[/[abc]@example\.com/] }.sort
  end
end
