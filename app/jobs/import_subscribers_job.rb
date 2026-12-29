# Streams a CSV file attached to a Subscribers::Import and upserts each row
# as a Subscriber on the import's team. Idempotent: looks up by external_id
# when present, otherwise by email. Per-row validation errors are captured
# in the import's errors_log rather than aborting the run. Progress is
# flushed to the import record every PROGRESS_INTERVAL rows so the UI can
# show live counts. When the app is stopping, the job saves where it is, puts
# itself back on the queue and ends, and the next run carries on from there. An
# import whose worker was killed doesn't run again (InterruptedImportsJob).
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
  # A big file takes minutes, and other jobs need this queue's threads too (see
  # config/queue.yml). The duration only has to be longer than any import: one
  # that ends or is killed gives its place back without it.
  limits_concurrency to: 2, key: "imports", duration: 24.hours

  PROGRESS_INTERVAL = 100
  CHUNK_SIZE = 500
  MAX_ERRORS_LOGGED = 100
  MAX_UNKNOWN_STATUSES = 20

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

    unless import.processing?
      import.update_columns(status: "processing", started_at: Time.current,
        processed: 0, created_count: 0, updated_count: 0, error_count: 0,
        not_subscribed_count: 0, errors_log: [], unknown_statuses: {})
    end

    # A worker thread that is replaced while the app runs on leaves this set for
    # good (SendCampaignJob). Coming back again and again would never end.
    @ignore_stopping = queue_adapter.stopping?
    already_done = import.processed
    processed = 0
    created = import.created_count
    updated = import.updated_count
    errors = import.error_count
    not_subscribed = import.not_subscribed_count
    errors_log = import.errors_log
    unknown_statuses = Hash.new(0).merge(import.unknown_statuses)
    problem = nil

    stopped = catch(:stopping) do
      import.csv.open do |tempfile|
        format = read_format(tempfile.path, import.csv.filename.to_s)
        problem = problem_with(format)
        next if problem

        format.each_chunk(tempfile.path, CHUNK_SIZE) do |chunk|
          # The last row of a chunk has saved its counts.
          throw :stopping, true if stopping?
          chunk.each do |row|
            processed += 1
            next if processed <= already_done

            stopping = false
            # A row and the count that includes it are saved together, or neither is.
            import.transaction do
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

              stopping = stopping?
              if (processed % PROGRESS_INTERVAL).zero? || stopping
                import.update_columns(
                  processed: processed,
                  created_count: created,
                  updated_count: updated,
                  error_count: errors,
                  not_subscribed_count: not_subscribed,
                  errors_log: errors_log,
                  unknown_statuses: unknown_statuses
                )
              end
            end
            throw :stopping, true if stopping
          end
        end
      end
      false
    end

    # The worker is killed a few seconds from now, and a killed job isn't run
    # again. So end here, and carry on when the app is back.
    return retry_job(wait: 5.seconds) if stopped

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

  def stopping? = !@ignore_stopping && queue_adapter.stopping?

  # Reads the whole file once, before anyone is changed.
  def read_format(path, filename)
    format = Subscribers::ImportFormat.of(path, filename: filename)
    format.each_chunk(path, CHUNK_SIZE) do |chunk|
      throw :stopping, true if stopping?
      chunk.each { |row| format.survey(row) }
    end
    format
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
        find_by_email(team, email, format) || team.subscribers.new(email: email)
      else
        return {outcome: :error, email: nil, errors: ["missing external_id and email"]}
      end

    was_new = subscriber.new_record?
    verdict = format.verdict(row)

    # Always update email if provided (e.g. the row is keyed by external_id
    # but the email has changed in the source system).
    # Our own file doesn't change how an address is written.
    subscriber.email = email if email && !(format.ours? && subscriber.email&.casecmp?(email))
    name = format.name(row)
    subscriber.name = name if name
    new_tags = format.tags(row) - subscriber.tags
    subscriber.tags += new_tags if new_tags.any?
    subscriber.created_at = format.created_at(row) if was_new

    # Existing custom_attributes are preserved and merged.
    subscriber.custom_attributes = (subscriber.custom_attributes || {}).merge(format.custom_attributes(row))

    saved = subscriber.transaction(requires_new: true) do
      if format.ours? && !was_new && same_status?(team, subscriber, verdict)
        subscriber.save
      elsif verdict.status.in?(%i[unsubscribed bounced complained])
        mark_gone(subscriber, verdict, dated: !format.ours?)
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

  # Our own file can have two rows for one address. The one without an
  # external_id is then the one without an external_id.
  def find_by_email(team, email, format)
    return team.subscribers.find_by_email(email) unless format.ours?
    team.subscribers.with_email(email).order(Arel.sql("external_id IS NOT NULL"), :id).first
  end

  # Then there's nothing to do, for the other rows of that address either.
  def same_status?(team, subscriber, verdict)
    reason, suppressed_at = team.suppressions.where(email: subscriber.email.downcase).pick(:reason, :suppressed_at)
    status, since = Subscribers::MailStatus.of(subscribed: subscriber[:subscribed], reason:, suppressed_at:,
      **subscriber.slice(:unsubscribed_at, :bounced_at, :complained_at).symbolize_keys)
    [status, since.to_i] == [verdict.status.to_s, verdict.at.to_i]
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

  # `dated`: give someone the file has no date for today's.
  def mark_gone(subscriber, verdict, dated: true)
    column = {unsubscribed: :unsubscribed_at, bounced: :bounced_at, complained: :complained_at}.fetch(verdict.status)
    # Someone who had unsubscribed without a date did so before this file.
    new_to_it = subscriber.new_record? || subscriber[:subscribed] || verdict.status != :unsubscribed
    subscriber[column] ||= verdict.at || (Time.current if new_to_it && dated)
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
