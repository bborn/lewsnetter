require "smarter_csv"

# Streams a CSV file attached to a Subscribers::Import and upserts each row
# as a Subscriber on the import's team. Idempotent: looks up by external_id
# when present, otherwise by email. Per-row validation errors are captured
# in the import's errors_log rather than aborting the run. Progress is
# flushed to the import record every PROGRESS_INTERVAL rows so the UI can
# show live counts.
#
# Subscribers::ImportFormat knows the columns and statuses, of our own files
# and of other tools' exports. Any other column is folded into the
# subscriber's custom_attributes JSON column.
#
# An import never brings back someone who left. When any row of the team with
# that address is unsubscribed, or the address is suppressed, "subscribed" in
# the file changes nothing. The other way round, someone the file says has left
# is unsubscribed on every row with that address. A status that doesn't tell
# (pending, unknown, empty) only counts for new people: they come in as not
# subscribed.
class ImportSubscribersJob < ApplicationJob
  queue_as :default

  PROGRESS_INTERVAL = 100
  CHUNK_SIZE = 500
  MAX_ERRORS_LOGGED = 100
  MAX_UNKNOWN_STATUSES = 20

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
  CSV_OPTIONS = {
    chunk_size: CHUNK_SIZE,
    convert_values_to_numeric: false,
    acceleration: false
  }.freeze

  def perform(import_id)
    import = Subscribers::Import.find(import_id)

    unless import.csv.attached?
      import.update_columns(
        status: "failed",
        notes: "No CSV attachment found.",
        finished_at: Time.current
      )
      return
    end

    import.update_columns(status: "processing", started_at: Time.current,
      processed: 0, created_count: 0, updated_count: 0, error_count: 0,
      not_subscribed_count: 0, errors_log: [], unknown_statuses: {})

    created = 0
    updated = 0
    errors = 0
    processed = 0
    not_subscribed = 0
    errors_log = []
    unknown_statuses = Hash.new(0)
    problem = nil

    import.csv.open do |tempfile|
      format = read_format(tempfile.path, import.csv.filename.to_s)
      problem = problem_with(format)
      next if problem

      SmarterCSV.process(tempfile.path, CSV_OPTIONS) do |chunk|
        chunk.each do |row|
          processed += 1
          result = upsert_row(import.team, row, format)
          not_subscribed += 1 if result[:not_subscribed]
          result[:unknown].to_a.each do |value|
            value = value.truncate(60)
            unknown_statuses[value] += 1 if unknown_statuses.key?(value) || unknown_statuses.size < MAX_UNKNOWN_STATUSES
          end

          case result[:outcome]
          when :created then created += 1
          when :updated then updated += 1
          when :error
            errors += 1
            if errors_log.size < MAX_ERRORS_LOGGED
              errors_log << {row: processed, email: result[:email], errors: result[:errors]}
            end
          end

          if (processed % PROGRESS_INTERVAL).zero?
            import.update_columns(
              processed: processed,
              created_count: created,
              updated_count: updated,
              error_count: errors,
              not_subscribed_count: not_subscribed,
              errors_log: errors_log
            )
          end
        end
      end
    end

    if problem
      import.update_columns(status: "failed", notes: problem, finished_at: Time.current)
      return
    end

    import.update_columns(
      status: "completed",
      processed: processed,
      total_rows: processed,
      created_count: created,
      updated_count: updated,
      error_count: errors,
      not_subscribed_count: not_subscribed,
      errors_log: errors_log,
      unknown_statuses: unknown_statuses,
      finished_at: Time.current
    )
  rescue => e
    Rails.logger.error("[ImportSubscribersJob] Failed import #{import_id}: #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.first(10).join("\n")) if e.backtrace
    Subscribers::Import.where(id: import_id).update_all(
      status: "failed",
      notes: "#{e.class}: #{e.message}",
      finished_at: Time.current
    )
    raise
  end

  private

  # Reads the whole file once, before anyone is changed.
  def read_format(path, filename)
    reader = SmarterCSV::Reader.new(path, CSV_OPTIONS)
    format = nil
    reader.process do |chunk|
      format ||= Subscribers::ImportFormat.new(reader.headers, filename: filename)
      chunk.each { |row| format.survey(row) }
    end
    format || Subscribers::ImportFormat.new(reader.headers, filename: filename)
  end

  # Why this file can't be imported at all, or nil.
  def problem_with(format)
    unless format.identifies_people?
      return "Nothing was imported: there is no email column. The file has #{format.columns.first(30).join(", ")}."
    end

    column, examples = format.misleading_column
    return unless column

    "Nothing was imported: the column \"#{column}\" has no status we know (#{examples.map { it.truncate(60) }.join(", ")}). " \
      "If it isn't about email, give the column another name and import the file again."
  end

  # Find-or-initialize the Subscriber, assign mapped attributes, save.
  # `row` is a SmarterCSV hash with downcased, symbolized keys; blank values
  # are absent from the hash. Returns
  # {outcome: :created|:updated|:error, email:, errors:}.
  def upsert_row(team, row, format)
    external_id = format.external_id(row)
    email = format.email(row)

    subscriber =
      if external_id
        team.subscribers.find_or_initialize_by(external_id: external_id)
      elsif email
        team.subscribers.find_by_email(email) || team.subscribers.new(email: email)
      else
        return {outcome: :error, email: nil, errors: ["missing external_id and email"]}
      end

    was_new = subscriber.new_record?
    verdict = format.verdict(row)

    # Always update email if provided (e.g. the row is keyed by external_id
    # but the email has changed in the source system).
    subscriber.email = email if email
    name = format.name(row)
    subscriber.name = name if name
    subscriber.tags |= format.tags(row)

    # Existing custom_attributes are preserved and merged.
    # Keys are stringified since custom_attributes is a JSON column.
    imported = format.custom_attributes(row).compact.stringify_keys
    subscriber.custom_attributes = (subscriber.custom_attributes || {})
      .merge(Subscribers::AttributeNormalizer.call(imported))

    saved = subscriber.transaction do
      if verdict.status.in?(%i[unsubscribed bounced complained])
        mark_gone(subscriber, verdict)
        subscriber.save && take_off_the_list(team, subscriber, verdict)
      else
        subscribe(team, subscriber, verdict)
        subscriber.save
      end
    end

    if saved
      {outcome: was_new ? :created : :updated, email: subscriber.email, errors: [],
       not_subscribed: !subscriber[:subscribed], unknown: verdict.unknown}
    else
      {outcome: :error, email: subscriber.email, errors: subscriber.errors.full_messages}
    end
  rescue => e
    {outcome: :error, email: email, errors: ["#{e.class}: #{e.message}"]}
  end

  # Only for someone new, or an address nobody has left.
  def subscribe(team, subscriber, verdict)
    subscriber.subscribed = false if verdict.status == :doubtful && subscriber.new_record?
    return if subscriber.persisted? && !subscriber.subscribed_in_database

    # An address that was here already keeps what it has.
    known = subscriber.persisted? && subscriber.email.casecmp?(subscriber.email_in_database)
    return if known || !left?(team, subscriber.email)

    subscriber.subscribed = false
    subscriber.unsubscribed_at ||= team.subscribers.with_email(subscriber.email).unsubscribed.minimum(:unsubscribed_at)
  end

  def left?(team, email)
    team.subscribers.with_email(email).unsubscribed.exists? || Suppression.for_team_emails(team, [email]).any?
  end

  def mark_gone(subscriber, verdict)
    column = {unsubscribed: :unsubscribed_at, bounced: :bounced_at, complained: :complained_at}.fetch(verdict.status)
    # Someone who had unsubscribed without a date did so before this file.
    new_to_it = subscriber.new_record? || subscriber[:subscribed] || verdict.status != :unsubscribed
    subscriber[column] ||= verdict.at || (Time.current if new_to_it)
    subscriber.subscribed = false
  end

  # The rest of what the team holds for that address. Always true.
  def take_off_the_list(team, subscriber, verdict)
    team.subscribers.with_email(subscriber.email).where.not(id: subscriber.id).each do |twin|
      mark_gone(twin, verdict)
      twin.save!
    end
    reason = {bounced: "hard_bounce", complained: "complaint"}[verdict.status]
    Suppression.suppress(team: team, email: subscriber.email, reason: reason, source: "import") if reason
    true
  end
end
