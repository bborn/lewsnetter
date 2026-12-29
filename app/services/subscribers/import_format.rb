require "smarter_csv"

# What the columns of an uploaded CSV mean, and what each row says about
# whether we may email that person. Understands our own files and the exports
# of Mailchimp, Kit, Flodesk and Substack.
#
# The columns are SmarterCSV's keys (:email_address for "Email Address").
class Subscribers::ImportFormat
  EMAIL = %w[email emailaddress subscriberemail].freeze
  FULL_NAME = %w[name fullname].freeze
  FIRST_NAME = %w[firstname fname].freeze
  LAST_NAME = %w[lastname lname surname].freeze
  STATUS = %w[status subscriptionstatus subscriberstatus emailstatus].freeze

  # Without capitals, spaces and punctuation. What isn't here is :unknown.
  STATUSES = {
    "subscribed" => :subscribed, "active" => :subscribed, "confirmed" => :subscribed,
    "unsubscribed" => :unsubscribed, "cancelled" => :unsubscribed, "canceled" => :unsubscribed,
    "cleaned" => :bounced, "bounced" => :bounced,
    "complained" => :complained, "spam" => :complained, "markedasspam" => :complained,
    "blocked" => :doubtful, "unconfirmed" => :doubtful, "pending" => :doubtful, "nonsubscribed" => :doubtful,
    "inactive" => :doubtful, "archived" => :doubtful, "deleted" => :doubtful
  }.freeze

  # Our own `subscribed` column.
  YES_NO = STATUSES.merge(
    %w[true 1 yes y t].index_with(:subscribed), %w[false 0 no n f].index_with(:unsubscribed)
  ).freeze

  # When a row says two things, the last of these wins.
  WEAKEST_FIRST = %i[subscribed doubtful unsubscribed bounced complained].freeze

  # SmarterCSV reads each row into a hash with downcased, symbolized keys
  # (mirroring the old `header_converters: :downcase`). We keep its 1.x
  # defaults — blank values are dropped from the row hash — but disable
  # numeric coercion so every value stays a String, matching the stdlib CSV
  # behavior the importer was written against (e.g. a numeric external_id or
  # custom attribute isn't silently turned into an Integer). chunk_size lets
  # us stream large files in batches rather than buffering the whole file.
  #
  # `acceleration: false` selects the pure-Ruby parser. The C extension is
  # built with `-march=native` in its extconf.rb; when bundler-cache reuses a
  # native build across GitHub Actions runners with different CPUs, the cached
  # `.so` SIGILLs on first call. The Ruby path is still faster than the
  # stdlib `CSV.foreach` the importer used to use, and import throughput is
  # bounded by the DB upsert per row anyway — not the parser.
  CSV_OPTIONS = {convert_values_to_numeric: false, acceleration: false}.freeze

  # `status` is one of WEAKEST_FIRST, or nil when the file says nothing.
  # `at` is when it happened, if the file says so. `unknown` has the values
  # nobody recognised, and "" for an empty one.
  Verdict = Data.define(:status, :at, :unknown)

  # The format of the file at `path`.
  def self.of(path, filename: "")
    ours = Subscribers::DownloadFormat.of(path)
    return ours if ours

    reader = SmarterCSV::Reader.new(path, {**CSV_OPTIONS, chunk_size: 100})
    # Also sets the headers when there are no rows.
    reader.process { break }
    new(reader.headers, filename: filename)
  end

  def initialize(columns, filename: "")
    @columns = columns.map(&:to_sym)
    @filename = plain(filename)
    # The names that Mailchimp itself gives to two of its files.
    @mailchimps_unsubscribed = filename.match?(/\Aunsubscribed_.*export/i)
    @mailchimps_cleaned = filename.match?(/\Acleaned_.*export/i) && mailchimp?
    @seen = Hash.new { |seen, column| seen[column] = {known: false, unknown: [], regions: false} }
    @dated = false
  end

  attr_reader :columns

  # Yields the rows in arrays of up to `size`.
  def each_chunk(path, size, &) = SmarterCSV.process(path, {**CSV_OPTIONS, chunk_size: size}, &)

  # Is it the file that Subscribers::Download writes?
  def ours? = false

  # Call with every row before the first verdict: one row alone doesn't tell
  # what a status column is about, or a date column without a date.
  def survey(row)
    @dated ||= date_columns.any? { row[it].present? }
    possible_status_columns.each do |column|
      next if row[column].blank?

      seen = @seen[column]
      if column == state_column && Subscribers::Regions.include?(row[column])
        seen[:regions] = true
      elsif meaning(column, row[column]) == :unknown
        seen[:unknown] |= [row[column].to_s.strip] if seen[:unknown].size < 3
      else
        seen[:known] = true
      end
    end
  end

  # A column that has the name of a status and is about something else, with
  # some of its values: "State" with Bavaria. Nil if there's none.
  def misleading_column
    @seen.find { |column, seen| !seen[:known] && !address?(column) }&.then { |column, seen| [column, seen[:unknown]] }
  end

  def identifies_people? = email_column.present? || external_id_column.present?

  def email(row) = row[email_column]&.strip.presence

  def external_id(row) = row[external_id_column].presence

  # Nil when the row has none.
  def name(row)
    find(FULL_NAME).then { row[it] }.presence ||
      [row[find(FIRST_NAME)], row[find(LAST_NAME)]].compact_blank.join(" ").presence
  end

  # Mailchimp writes them as "One","Two, too" inside the cell, others as One, Two.
  def tags(row)
    row[tags_column].to_s.scan(/\s*"((?:[^"]|"")*)"\s*(?=,|\z)|([^,]+)/)
      .map { |quoted, bare| quoted ? quoted.gsub('""', '"') : bare.strip }.compact_blank.uniq
  end

  # Everything else. The parts of a name stay in here too, for merge tags.
  # Keys are stringified since custom_attributes is a JSON column.
  def custom_attributes(row)
    others = row.except(email_column, external_id_column, column("name"), tags_column, email_disabled_column,
      unsubscribed_column, cleaned_column, *status_columns)
    Subscribers::AttributeNormalizer.call(others.compact.stringify_keys)
  end

  # Since when the other tool has known this person, or nil.
  def created_at(row) = past_time(row[column("createdat")])

  def verdict(row)
    unknown = []
    said = status_columns.filter_map do |column|
      # A blank `subscribed` has always meant "not in this file", and a
      # "State" without any value isn't a status.
      next if row[column].blank? && (column == subscribed_column || (column == state_column && !@seen.key?(column)))

      meaning = meaning(column, row[column])
      unknown << row[column].to_s.strip if meaning == :unknown
      next :doubtful if meaning == :unknown || (meaning == :unsubscribed && about_a_plan?(row[column]))
      meaning
    end
    said << :unsubscribed if YES_NO[plain(row[email_disabled_column])] == :subscribed
    # Anything written there counts, also a date we can't read.
    said << :unsubscribed if row[unsubscribed_column].present?
    said << :bounced if row[cleaned_column].present?
    said.concat(whole_file)
    status = said.max_by { WEAKEST_FIRST.index(it) }
    at = {unsubscribed: unsubscribed_column, bounced: cleaned_column}[status]
    Verdict.new(status:, at: past_time(row[at]), unknown:)
  end

  # The columns that hold a status. Only right after the survey.
  def status_columns = possible_status_columns.reject { address?(it) }

  private

  def possible_status_columns
    @possible_status_columns ||= begin
      named = [subscribed_column, *columns.select { plain(it).in?(STATUS) }].compact
      # Kit calls it "State". So does an address, so it only counts when
      # nothing else in the file says who is subscribed.
      named = [state_column].compact if named.empty? && !email_disabled_column && !mailchimp?
      named
    end
  end

  # A "State" with nothing but states and provinces.
  def address?(column)
    column == state_column && @seen.key?(column) && @seen[column] == {known: false, unknown: [], regions: true}
  end

  def meaning(column, value)
    ((column == subscribed_column) ? YES_NO : STATUSES).fetch(plain(value), :unknown)
  end

  # Next to a value we don't know, such as "trial", it can be a subscription
  # to a product that was cancelled, and not the emails.
  def about_a_plan?(value) = plain(value).in?(%w[cancelled canceled]) && @seen.any? { |_, seen| seen[:unknown].any? || seen[:regions] }

  # Mailchimp has no status column. It gives one file per status. People put
  # those together, so when there are dates, each row counts by its own.
  def whole_file
    @whole_file ||= [
      *(said_by_columns if mailchimp? && !@dated),
      *(said_by_name unless rows_have_a_status? || @dated),
      *(said_by_mailchimps_name unless rows_have_a_status?)
    ].compact
  end

  # Also for a row without a date.
  def said_by_mailchimps_name = [(:unsubscribed if @mailchimps_unsubscribed), (:bounced if @mailchimps_cleaned)]

  def said_by_columns = [(:unsubscribed if unsubscribed_column), (:bounced if cleaned_column)]

  # Only for a file that says nothing itself: people give their files any name,
  # such as "subscribed and unsubscribed.csv".
  def said_by_name
    [
      (:unsubscribed if @filename.include?("unsubscribed")),
      (:doubtful if @filename.include?("nonsubscribed")),
      # People also call a list "cleaned" after tidying it up.
      (:bounced if mailchimp? && @filename.include?("cleaned"))
    ]
  end

  def rows_have_a_status?
    email_disabled_column.present? || status_columns.any? { it != state_column || @seen.key?(it) }
  end

  def mailchimp? = column("leid").present? && column("euid").present?

  def email_column = find(EMAIL)

  def external_id_column = column("externalid")

  def tags_column = column("tags")

  def subscribed_column = column("subscribed")

  def state_column = column("state")

  def email_disabled_column = column("emaildisabled")

  def unsubscribed_column = column("unsubtime")

  def cleaned_column = column("cleantime")

  def date_columns = [unsubscribed_column, cleaned_column].compact

  def column(name) = find([name])

  # The first of these names that the file has.
  def find(names)
    @found ||= {}
    @found.fetch(names) { @found[names] = names.filter_map { |name| columns.find { plain(it) == name } }.first }
  end

  def plain(text) = text.to_s.downcase.gsub(/[^[:alnum:]]/, "")

  def past_time(text)
    time = Time.zone.parse(text.to_s)
    time if time&.past? && time.year > 1990
  rescue ArgumentError
    nil
  end
end
