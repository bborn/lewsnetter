require "test_helper"
require "csv"

# "Download CSV", and the same file coming back in through the import.
class DownloadSubscribersTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  FIXED = %w[external_id email name status status_changed_at tags created_at].freeze

  setup do
    @user = create(:onboarded_user)
    @team = @user.current_team
    sign_in @user
  end

  def add(name, team: @team, **attributes)
    team.subscribers.create!(email: "#{name}@example.com", external_id: name.to_s, **attributes)
  end

  def download(team = @team, **params)
    post account_team_subscribers_download_url(team), params: params
    assert_response :ok
    response.body.dup.force_encoding("UTF-8")
  end

  # Without the mark for Excel, as [headings, *rows].
  def table(csv) = CSV.parse(csv.delete_prefix("\uFEFF"))

  def import(csv, team, filename: "subscribers.csv")
    import = team.subscriber_imports.new
    import.csv.attach(io: StringIO.new(csv), filename: filename, content_type: "text/csv")
    import.save!
    ImportSubscribersJob.perform_now(import.id)
    assert_equal ["completed", 0], import.reload.values_at(:status, :error_count), import.errors_log.inspect
    import
  end

  def rows_of(team)
    [team.subscribers.reload.order(:id).map { it.attributes.except("id", "team_id", "updated_at") },
      team.suppressions.reload.map { [it.email, it.reason, it.suppressed_at] }.sort]
  end

  # Every kind of person and value, made up.
  def fill(team)
    ago = ->(days) { days.days.ago.change(usec: 0) }
    add(:ann, team:, name: "Ann \"Annie\" Lee, Jr. 🎉", created_at: ago[400], tags: ["VIP", "Two, too", 'Say "hi"', " edge ", "=1+1", "line\nbreak"],
      custom_attributes: {"First Name" => "Ann", "age" => 41, "score" => -1.5, "vip" => true, "zip" => "02134", "code" => "90210", "address" => {"city" => "Köln", "lines" => ["a", 1, nil]}, "mixed" => 5, "topics" => ["Roses", "Herbs, fresh"], "size (number)" => "42", "status" => "gold", "note" => "a\r\nb", "empty" => ""})
    add(:ben, team:, name: "=HYPERLINK(\"https://example.com\")", created_at: ago[300], subscribed: false, unsubscribed_at: ago[30], tags: ["=cmd"],
      custom_attributes: {"age" => 3.0, "vip" => false, "mixed" => "5", "=formula" => "+1 555 0100", "tabs" => "a,b", "note" => "'=quoted already"})
    add(:cat, team:, name: "", subscribed: false, bounced_at: ago[20], created_at: ago[200], custom_attributes: {"mixed" => [true]})
    add(:dan, team:, name: "\tDan", subscribed: false, unsubscribed_at: ago[15], complained_at: ago[10], created_at: ago[100])
    add(:eve, team:, name: "Eve", created_at: ago[90])
    add(:fay, team:, name: "'Fay", created_at: ago[80])
    add(:gus, team:, name: "Gus", subscribed: false, created_at: ago[70])
    %w[7 8].each { |id| team.subscribers.create!(external_id: id, email: "twin@example.com", name: "Twin #{id}", subscribed: false, unsubscribed_at: ago[9], created_at: ago[60]) }
    team.subscribers.create!(email: "-noid@example.com", name: "@noid", created_at: ago[50])
    Suppression.suppress(team:, email: "eve@example.com", reason: "manual").update!(suppressed_at: ago[5])
    Suppression.suppress(team:, email: "cat@example.com", reason: "hard_bounce").update!(suppressed_at: ago[20])
    Suppression.suppress(team:, email: "dan@example.com", reason: "complaint").update!(suppressed_at: ago[10])
    Suppression.suppress(team:, email: "fay@example.com", reason: "repeated_soft_bounce").update!(suppressed_at: ago[4])
  end

  test "into an empty team: everything comes back" do
    fill(@team)
    csv = download
    other = create(:team)
    assert_equal 10, import(csv, other).created_count

    old, new = [@team, other].map { |team| team.subscribers.reload.order(:id).to_a }
    same = %w[external_id email name tags custom_attributes created_at]
    old.zip(new) { |before, after| assert_equal before.attributes.slice(*same), after.attributes.slice(*same) }
    old.zip(new) { |before, after| assert_equal before.custom_attributes.transform_values(&:class), after.custom_attributes.transform_values(&:class) }

    create(:membership, user: @user, team: other, role_ids: ["admin"])
    assert_equal csv, download(other), "status and dates too"
    assert_equal %w[ann noid], other.subscribers.subscribed.map { it.email[/\w+(?=@)/] }.sort
  end

  test "into the same team: nothing changes" do
    fill(@team)
    @team.subscribers.create!(external_id: "9", email: "mixed@example.com", subscribed: false, unsubscribed_at: 3.days.ago)
    @team.subscribers.create!(external_id: "10", email: "mixed@example.com").update!(subscribed: true)
    @team.subscribers.create!(external_id: "11", email: "half@example.com", name: "With")
    @team.subscribers.create!(email: "half@example.com", name: "Without")
    before = rows_of(@team)
    updated = @team.subscribers.pluck(:id, :updated_at)
    csv = download
    travel 1.day
    import(csv, @team)
    assert_equal before, rows_of(@team)
    assert_equal updated, @team.subscribers.reload.pluck(:id, :updated_at)
    assert_equal csv, download
  end

  test "an address with a row that left and one that didn't is off the list in another team" do
    @team.subscribers.create!(external_id: "9", email: "mixed@example.com", subscribed: false)
    @team.subscribers.create!(external_id: "10", email: "mixed@example.com").update!(subscribed: true)
    import(download, other = create(:team))
    assert_equal [false, false], other.subscribers.map { it[:subscribed] }
  end

  test "someone who left after the download stays off the list" do
    add(:ann)
    csv = download
    @team.subscribers.sole.update!(subscribed: false, unsubscribed_at: Time.current)
    import(csv, @team)
    assert_equal false, @team.subscribers.reload.sole[:subscribed]
  end

  test "the name of the file doesn't say who left" do
    add(:ann)
    import(download, other = create(:team), filename: "unsubscribed-2027-01-01.csv")
    assert other.subscribers.sole[:subscribed]
  end

  test "a file that a spreadsheet saved again, with other separators and typed values" do
    add(:ann, custom_attributes: {"age" => 4, "vip" => true})
    headings, row = table(download)
    row[-2..] = ["forty", "YES"]
    import([headings, row].map { it.to_csv(col_sep: ";") }.join, other = create(:team))
    assert_equal({"age" => "forty", "vip" => true}, other.subscribers.sole.custom_attributes)
  end

  test "headings say what is in a field, and each name survives" do
    add(:ann, custom_attributes: {"plan" => "pro", "age" => 4, "vip" => false, "address" => {"a" => 1}, "mixed" => 1, "size (number)" => "4", "x (text)" => "y", "Status" => "gold", "email" => 5, "nothing" => nil})
    add(:ben, custom_attributes: {"mixed" => "1", "age" => nil})
    headings, ann, ben = table(download)
    assert_equal FIXED, headings.first(7)
    assert_equal({"Status (text)" => "gold", "address (JSON)" => '{"a":1}', "age (number)" => "4", "email (number)" => "5", "mixed (JSON)" => "1",
      "nothing" => nil, "plan" => "pro", "size (number) (text)" => "4", "vip (yes/no)" => "no", "x (text) (text)" => "y"}, headings.drop(7).zip(ann.drop(7)).to_h)
    assert_equal '"1"', headings.zip(ben).to_h["mixed (JSON)"]
  end

  test "nothing that could run in a spreadsheet does, and numbers stay numbers" do
    ["=1+1", "+1", "-1", "@SUM(A1)", "\t=1", "\r=1", "\n=1"].each_with_index do |bad, i|
      add("p#{i}", name: bad, tags: [bad.strip.presence || bad], custom_attributes: {"text" => bad, "#{bad}#{i}" => "x", "less" => -5})
    end
    @team.subscribers.create!(email: "=mail@example.com", external_id: "=id")
    cells = table(download).flatten.compact
    assert_empty cells.grep(/\A[=+\-@\t\r\n]/) - ["-5"]
    assert_includes cells, "'=1+1"
    assert_includes cells, "'=id"
    assert_includes cells, "-5"
  end

  # With German or French settings Excel splits at semicolons, also inside quotes.
  test "nothing runs when a spreadsheet splits the cells at semicolons" do
    texts = ["x;=1+1", "x;=1+1;y", "x;@SUM(1)", ";+1", "x;\"=1+1;y", "x;\"=1+1\";y", "x\n=1+1;y", "\n=1", "x;\n\n=1", "x;'=1"]
    texts.each_with_index do |bad, i|
      @team.subscribers.create!(email: "p#{i}@example.com", external_id: bad, name: bad, tags: [bad, "b"],
        custom_attributes: {"text" => bad, "json" => [bad, {bad => -5}], "mixed" => i.even? ? bad : -i, "less" => -5, bad => "x", "#{bad} 2" => -1})
    end
    csv = download
    assert_nothing_runs csv
    assert_equal texts.size, table(csv).drop(1).count { |row| row.include?("-5") }

    import(csv, other = create(:team))
    same = %w[external_id email name tags custom_attributes]
    assert_equal(*[@team, other].map { |team| team.subscribers.reload.order(:id).map { it.attributes.slice(*same) } })
  end

  test "any text comes back the same and can't run" do
    columns = Subscribers::DownloadColumns
    random = Random.new(1)
    texts = Array.new(3000) { Array.new(random.rand(9)) { "x;'\"=+-@\t\n\r, ".chars.sample(random:) }.join }
    texts.each do |text|
      assert_equal text, columns.unguard(columns.guard(text))
      assert_equal [text], columns.read_cell(columns.cell([text], :json), :json)
      assert_equal [text, :text], columns.read_heading(columns.heading(text, :text))
    end
    assert_nothing_runs texts.map { |text| ["1", columns.guard(text), columns.cell([text], :json), columns.heading(text, :text), columns.tags_cell([text, "b"]), "z"].to_csv }.join
  end

  # The whole file, headings too, with each separator a spreadsheet may use.
  def assert_nothing_runs(csv)
    csv = csv.delete_prefix("\uFEFF")
    assert_equal CSV.parse(csv).map { |row| row.map(&:to_s) }, spreadsheet_rows(csv, ",")
    [",", ";", "\t"].each do |separator|
      cells = spreadsheet_rows(csv, separator).flatten
      cells.reject! { it.match?(/\A-\d+\z/) } if separator == ","
      assert_empty cells.select { it.delete_prefix('"').start_with?("=", "+", "-", "@") }, "split at #{separator.inspect}"
    end
    # And however quotes are read: nothing right after a place where a cell can start.
    assert_empty csv.scan(/(?:\A|[;\t\r\n])"*[=+\-@].{0,9}/)
  end

  # Ruby's CSV refuses our file with another separator. A spreadsheet doesn't:
  # a quote counts only at the start of a cell, and what comes after the
  # closing one still belongs to the cell.
  def spreadsheet_rows(csv, separator)
    rows = [[]]
    text = StringScanner.new(csv)
    until text.eos?
      cell = text.skip(/"/) ? text.scan(/(?:[^"]|"")*/).gsub('""', '"').tap { text.skip(/"/) } : +""
      rows.last << cell + text.scan(/[^#{separator}\r\n]*/)
      rows << [] if text.scan(/#{separator}|\r?\n|\r/) != separator
    end
    rows.reject(&:empty?)
  end

  test "nobody we refuse to email is called subscribed" do
    reasons = {hard_bounce: "bounced", repeated_soft_bounce: "bounced", complaint: "complained", manual: "unsubscribed", gdpr_request: "unsubscribed", not_requested: "unsubscribed"}
    assert_equal Suppression::REASONS.sort, reasons.keys.map(&:to_s).sort
    reasons.each_key do |reason|
      add(reason)
      Suppression.suppress(team: @team, email: "#{reason}@example.com", reason: reason.to_s)
    end
    add(:both, subscribed: false, unsubscribed_at: 1.day.ago, bounced_at: 2.days.ago, complained_at: 3.days.ago)
    statuses = table(download).drop(1).to_h { |row| [row[0], row[3]] }
    assert_equal reasons.transform_keys(&:to_s).merge("both" => "complained"), statuses
  end

  test "a segment's file has the people in it now, and only this team's" do
    add(:ann, custom_attributes: {"plan" => "pro"})
    add(:ben, custom_attributes: {"plan" => "free", "secret" => "x"})
    add(:cat, team: create(:team), custom_attributes: {"plan" => "pro"})
    segment = @team.segments.create!(name: "Pro people", definition: {"predicate" => "json_extract(custom_attributes, '$.plan') = 'pro'"})
    headings, *rows = table(download(segment_id: segment.id))
    assert_equal [["ann"], "plan"], [rows.map(&:first), headings.last]
    assert_match(/filename="pro-people-\d{4}-\d\d-\d\d\.csv"/, response.headers["Content-Disposition"])
    add(:dan, custom_attributes: {"plan" => "pro"})
    assert_equal %w[ann dan], table(download(segment_id: segment.id)).drop(1).map(&:first)
    assert_equal %w[ann ben dan], table(download).drop(1).map(&:first)

    segment.update_columns(definition: {"predicate" => "no_such_column = 1"})
    post account_team_subscribers_download_url(@team, segment_id: segment.id)
    assert_redirected_to account_segment_url(segment)
  end

  test "only an admin of the team gets it" do
    add(:ann)
    other = create(:team)
    theirs = other.segments.create!(name: "Theirs")

    post account_team_subscribers_download_url(@team, segment_id: theirs.id)
    assert_response :not_found
    sign_in @user
    post account_team_subscribers_download_url(other)
    assert_response :not_found

    [[], ["editor"]].each do |roles|
      teammate = create(:onboarded_user)
      create(:membership, user: teammate, user_email: teammate.email, team: @team, role_ids: roles)
      sign_in teammate
      get account_team_subscribers_url(@team)
      assert_response :ok
      assert_select "form[action$='/subscribers/download']", 0
      post account_team_subscribers_download_url(@team)
      assert_response :redirect
      assert_no_match(/ann@example/, response.body)
    end

    sign_out :user
    post account_team_subscribers_download_url(@team)
    assert_redirected_to new_user_session_url
  end

  test "admins have the button on both pages, and an empty list has none" do
    segment = @team.segments.create!(name: "Everybody")
    [account_team_subscribers_url(@team), account_segment_url(segment)].each do |page|
      get page
      assert_select "form[action$='/subscribers/download']", 0
    end
    add(:ann)
    get account_team_subscribers_url(@team)
    assert_select "form[action$='/subscribers/download'][method=post][data-turbo=false] button", "Download CSV"
    get account_segment_url(segment)
    assert_select "form[action$='/subscribers/download'] input[name=segment_id][value='#{segment.id}']"
  end

  test "one at a time per team, without a cache, and one line in the log without addresses" do
    add(:ann)
    lock = File.open(Rails.root.join("tmp/downloads").tap(&:mkpath).join("team-#{@team.id}.lock"), File::RDWR | File::CREAT)
    lock.flock(File::LOCK_EX)
    post account_team_subscribers_download_url(@team)
    assert_redirected_to account_team_subscribers_url(@team)
    assert_match(/already has a download going on/, flash[:alert])
    lock.close

    log = StringIO.new
    Rails.logger.broadcast_to(extra = ActiveSupport::Logger.new(log))
    csv = download
    assert_equal ["no-store", csv.bytesize.to_s, "text/csv; charset=utf-8"], response.headers.values_at("Cache-Control", "Content-Length", "Content-Type")
    assert_includes log.string, "[subscribers download] user=#{@user.id} team=#{@team.id} segment=none rows=1"
    assert_no_match(/ann@example/, log.string)
  ensure
    Rails.logger.stop_broadcasting_to(extra) if extra
  end

  test "a download that fails halfway gives no file, and the next one works" do
    add(:ann)
    original = Subscribers::MailStatus.method(:of)
    Subscribers::MailStatus.define_singleton_method(:of) { |**| raise "halfway" }
    assert_raises(RuntimeError) { Subscribers::Download.new(@team, @team.subscribers).to_file }
    Subscribers::MailStatus.define_singleton_method(:of, original)
    assert_equal 2, table(download).size
  end

  test "a custom field that appears while it is reading isn't left out" do
    add(:ann)
    download = Subscribers::Download.new(@team, @team.subscribers)
    original = download.method(:custom_fields)
    times = 0
    download.define_singleton_method(:custom_fields) do |ids|
      original.call(ids).tap { Subscriber.find(ids.first).update!(custom_attributes: {"new" => 1}) if (times += 1) == 1 }
    end
    assert_equal [FIXED + ["new (number)"], 2], table(download.to_file.read.force_encoding("UTF-8")).then { [it.first, times] }
  end
end
