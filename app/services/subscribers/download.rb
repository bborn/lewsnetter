require "csv"

# Writes a team's subscribers, or some of them, as a CSV that comes back in
# through ImportSubscribersJob. Reads in batches, so the memory it takes
# hardly grows with the number of people.
class Subscribers::Download
  include Subscribers::DownloadColumns

  BATCH = 1000
  ATTEMPTS = 3

  class Busy < StandardError; end

  class ColumnsChanged < StandardError; end

  # `people` is a scope of the team's subscribers.
  def initialize(team, people)
    @team = team
    @people = people
  end

  # How many people are in the file.
  attr_reader :rows

  # The finished file, open and without a name on the disk, so that it's gone
  # once it is closed. Raises Busy when this team has a download going on.
  def to_file
    one_at_a_time do
      file = Tempfile.create("subscribers", anonymous: true)
      write(file)
      file.rewind
      file
    rescue
      file&.close
      raise
    end
  end

  def write(io)
    attempts ||= 1
    # Who is in it is decided once. A segment can be slow to run.
    ids = @people.reorder(nil).pluck(:id).uniq.sort
    kinds = custom_fields(ids)
    io.truncate(0)
    io.rewind
    # Without this mark Excel shows accents and emoji as gibberish.
    io.write("\uFEFF")
    csv = CSV.new(io)
    csv << FIXED + kinds.map { |name, kind| heading(name, kind) }
    @rows = 0
    ids.each_slice(BATCH) do |slice|
      batch(slice).each do |row|
        csv << row_for(row, kinds)
        @rows += 1
      end
    end
    io.flush
  rescue ColumnsChanged
    raise if (attempts += 1) > ATTEMPTS
    retry
  end

  private

  COLUMNS = %i[external_id email name subscribed unsubscribed_at bounced_at complained_at tags created_at custom_attributes].freeze

  def batch(ids)
    rows = @team.subscribers.where(id: ids).order(:id).pluck(*COLUMNS).map { |values| COLUMNS.zip(values).to_h }
    rows.each { |row| row[:reason], row[:suppressed_at] = suppressions[row[:email].downcase] }
  end

  # All at once: looking up a thousand encrypted addresses per batch took more
  # time than everything else together.
  def suppressions
    @suppressions ||= @team.suppressions.pluck(:email, :reason, :suppressed_at).to_h { |email, *rest| [email, rest] }
  end

  def row_for(row, kinds)
    status, since = Subscribers::MailStatus.of(**row.slice(:subscribed, :unsubscribed_at, :bounced_at, :complained_at, :reason, :suppressed_at))
    fields = attributes(row[:custom_attributes])
    # Saved since we looked at which fields there are.
    raise ColumnsChanged unless fields.all? { |name, value| fits?(value, kinds[name]) }

    [
      guard(row[:external_id]), guard(row[:email]), guard(row[:name]), status, since&.utc&.iso8601,
      tags_cell(Array(row[:tags]).map(&:to_s)), row[:created_at].utc.iso8601,
      *kinds.map { |name, kind| cell(fields[name], kind) }
    ]
  end

  def fits?(value, kind) = kind && (value.nil? || kind == :json || kind_of(value) == kind)

  def attributes(value) = value.is_a?(Hash) ? value : {}

  KINDS = {"text" => :text, "integer" => :number, "real" => :number, "true" => :yes_no, "false" => :yes_no, "array" => :json, "object" => :json}.freeze

  # Every custom field these people have, with its kind. One with several
  # kinds is JSON. SQLite reads them, which is much faster than loading them.
  def custom_fields(ids)
    found = Hash.new { |fields, name| fields[name] = [] }
    ids.each_slice(BATCH) do |slice|
      Subscriber.where(id: slice).where("json_type(subscribers.custom_attributes) = 'object'")
        .joins("JOIN json_each(subscribers.custom_attributes) AS field").distinct
        .pluck(Arel.sql("field.key"), Arel.sql("field.type"))
        .each { |name, type| found[name] |= [KINDS[type]].compact }
    end
    found.sort.to_h { |name, kinds| [name, (kinds.size > 1) ? :json : (kinds.first || :text)] }
  end

  # A lock on a file, because it goes away by itself when the process dies.
  def one_at_a_time
    folder = Rails.root.join("tmp/downloads").tap(&:mkpath)
    File.open(folder.join("team-#{@team.id}.lock"), File::RDWR | File::CREAT) do |lock|
      raise Busy unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      yield
    end
  end
end
