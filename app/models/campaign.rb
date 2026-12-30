class Campaign < ApplicationRecord
  # 🚅 add concerns above.

  # Audit trail — every create/update/destroy creates a `versions` row with a
  # column-level diff in `object_changes`. Lets the campaign show page (and
  # later: forensic SQL) answer "what was the exact body when this sent? who
  # edited it? when?" `updated_at` is filtered so save noise doesn't dilute
  # the history. See ApplicationController#user_for_paper_trail for whodunnit.
  has_paper_trail on: [:create, :update, :destroy],
    ignore: [:updated_at]

  # `sequence` marks the hidden campaign a SequenceStep owns. It is never
  # sendable on its own; SequenceStepSendJob sends it one subscriber at a
  # time. It exists so Deliveries, SES webhooks, tracking and delivery_stats
  # work for sequence emails without a parallel pipeline.
  STATUSES = %w[draft scheduled sending sent failed sequence].freeze

  # Mirror of EmailTemplate::ASSET_MAX_BYTES — keep these in lockstep.
  # Per-attachment cap, not aggregate; uploading several small images
  # is fine.
  ASSET_MAX_BYTES = 5.megabytes

  # Set by the campaign form. The send itself also writes scheduled_for, with
  # times that have just passed, so this can't be a rule for every save.
  attr_accessor :date_picked_by_person
  # 🚅 add attribute accessors above.

  belongs_to :team
  belongs_to :email_template, optional: true
  belongs_to :segment, optional: true
  belongs_to :sender_address, optional: true
  # 🚅 add belongs_to associations above.

  # Per-campaign image attachments (logos, hero images, inline content).
  # See EmailTemplate#assets for the design rationale (rails_storage_proxy_url,
  # validation strategy, 5 MB cap).
  has_many_attached :assets

  # Per-recipient delivery rows. Source of truth for engagement aggregations
  # (sent / delivered / bounced / complained / failed; opens + clicks land in
  # Phase 2). Destroyed with the campaign so postmortem data dies with it —
  # we don't keep an audit trail of deleted campaigns by design.
  has_many :deliveries, dependent: :destroy
  # Conversations with the agent in the email editor.
  has_many :chats, dependent: :destroy
  has_many :click_events, through: :deliveries
  has_many :open_events, through: :deliveries

  # 🚅 add has_many associations above.

  has_one :sequence_step, dependent: :nullify
  # 🚅 add has_one associations above.

  # Everything except sequence-step backing campaigns. Use for any list the
  # user sees as "my campaigns".
  scope :visible, -> { where.not(status: "sequence") }
  scope :draft, -> { where(status: "draft") }
  scope :scheduled, -> { where(status: "scheduled") }
  scope :sent, -> { where(status: "sent") }
  scope :due_for_sending, ->(now = Time.current) { scheduled.where(scheduled_for: ..now) }
  # On its way to people without anyone pressing a button again, so what it's
  # made of has to stay.
  scope :going_out, -> { where(status: %w[scheduled sending]).or(where(status: "failed").where.not(resume_at: nil)) }
  scope :due_to_resume, ->(now = Time.current) { where(status: "failed", resume_at: ..now) }
  # 🚅 add scopes above.

  # The editor saves a draft before its subject is written. It can't be
  # scheduled like that, and the send check stops it too.
  validates :subject, presence: true, unless: -> { draft? && body_blocks? }
  # Inboxes show about 60 characters. The room above that is for merge tags:
  # a subject that picks its wording with if/elsif can run to thousands.
  SUBJECT_MAX = 10_000
  PREHEADER_MAX = 10_000
  validates :subject, length: {maximum: SUBJECT_MAX}, if: :will_save_change_to_subject?
  validates :preheader, length: {maximum: PREHEADER_MAX}, if: :will_save_change_to_preheader?
  validates :status, inclusion: {in: STATUSES}
  validates :email_template, scope: true
  validates :segment, scope: true
  # Not `scope: true`: valid_sender_addresses lists only verified senders for
  # the form, and a draft may use one of the team's senders before it is.
  validate :sender_address_belongs_to_team
  validate :body_present_in_some_form
  validate :sequence_status_is_permanent
  validate :sequence_content_comes_from_step, on: :update
  validate :send_status_cannot_be_reopened, on: :update
  validate :sent_content_is_permanent, on: :update
  validate :plain_text_requires_markdown_body
  validate :body_blocks_are_valid
  validate :assets_must_be_images_under_max_size
  validate :picked_date_is_ahead, if: :date_picked_by_person
  # 🚅 add validations above.

  # Single-axis invariant for the Format control: a plain-text campaign never
  # carries a template. Enforced as a callback (not just in the form) so the
  # MCP/API path can't persist the contradictory state either.
  before_validation :clear_template_when_plain_text
  before_validation :return_edited_schedule_to_draft, on: :update
  before_save :clear_unscheduled_reason
  before_update :cancel_automatic_resume
  before_update :stop_waiting_when_edited
  before_update :draft_without_date
  before_destroy :keep_while_step_exists, prepend: true
  # 🚅 add callbacks above.

  # 🚅 add delegations above.

  STATUSES.each do |s|
    define_method("#{s}?") { status == s }
  end

  # Is the wording still open? Once a campaign is sending or sent it is the
  # record of what went out, and a sequence step's email is edited in its step.
  def content_editable?
    !status.in?(%w[sending sent sequence])
  end

  # Marketing email needs an unsubscribe link, a postal address and one-click
  # unsubscribe headers. Everything is marketing except the steps of a
  # sequence marked transactional.
  def marketing?
    !(sequence? && sequence_step&.sequence&.transactional?)
  end

  # The subject as a person would read it, for titles, lists and
  # breadcrumbs. A subject with Liquid logic tags ({% if %}, {% case %},
  # {% assign %}) is rendered with no recipient data, which gives its
  # generic wording. Output tags like {{ first_name }} stay as written so
  # the reader can see where personalisation goes. Plain subjects come
  # back unchanged.
  def display_subject(source = subject)
    raw = source.to_s
    return raw unless raw.include?("{%")

    protected_outputs = raw.gsub(/\{\{.*?\}\}/m) { |tag| "{% raw %}#{tag}{% endraw %}" }
    rendered = LimitedLiquid.render(Liquid::Template.parse(protected_outputs, error_mode: :lax)).squish
    (rendered.blank? || rendered.include?("Liquid error")) ? raw : rendered
  rescue Liquid::Error, LimitedLiquid::TooMuchWork
    raw
  end

  # Breadcrumbs use label_string. BulletTrain reads the saved value
  # (subject_was) so an unsaved edit can't relabel the page.
  def label_string
    display_subject(subject_was || subject).presence || super
  end

  # Can this campaign be sent now? Only draft and scheduled campaigns are
  # sendable — anything that is already in flight, completed, or failed should
  # require an explicit re-draft or duplication step before going out again.
  # The send-now flow + view buttons gate on this.
  def sendable?
    draft? || scheduled?
  end

  # A campaign with no segment goes to every subscribed contact, so it only
  # goes out once someone confirmed that: the all-subscribers flag on
  # campaigns_schedule / campaigns_send_now, or the count confirm on the
  # Send and Resume buttons. SendCampaignJob re-checks this when it claims.
  def audience_confirmed?
    segment_id.present? || all_subscribers_confirmed?
  end

  # A "sending" campaign with no new Delivery rows (and no claim) for this
  # long is treated as stuck: its worker died mid-send.
  STUCK_SENDING_AFTER = 15.minutes

  # Can an interrupted send be picked up where it stopped? Failed sends can,
  # and so can sends stuck in "sending" with no recent activity. Resuming
  # only mails subscribers without a Delivery for this campaign (see
  # SendCampaignJob), so it can't re-mail anyone already sent to.
  def resumable?(now: Time.current)
    return true if failed?
    sending? && last_send_activity_at <= now - STUCK_SENDING_AFTER
  end

  # Its worker died and the queue didn't start the job again.
  def abandoned? = sending? && resumable?

  # Campaigns share the sending worker in config/queue.yml with sequences, and
  # can take hours, so some of its threads are left for those. More campaigns
  # through one AWS account wouldn't go any faster, because they share its pace.
  AT_ONCE = 6
  AT_ONCE_PER_ACCOUNT = 2

  # Campaigns going out right now, across all teams.
  def self.being_sent = uncached { where(status: "sending").includes(team: :ses_configuration).reject(&:abandoned?) }

  # Is there a place for this one? SQLite has one writer at a time, so asked
  # in a transaction the answer holds until that ends.
  def room_to_send?
    others = self.class.being_sent.reject { it.id == id }
    account = ses_account_key
    others.size < AT_ONCE && (account.nil? || others.count { it.ses_account_key == account } < AT_ONCE_PER_ACCOUNT)
  end

  # The AWS account it goes through. Nil without one, or when the team's keys
  # can't be read.
  def ses_account_key
    config = team.ses_configuration
    config.pace_key if config&.configured?
  rescue ActiveRecord::Encryption::Errors::Base
    nil
  end

  # Due, and only kept back by other campaigns.
  def waiting_for_room? = (send_due? || resume_due?) && !room_to_send?

  # Why it doesn't fit in what its AWS account may send in a day, or nil.
  # `later`: for a send on another day.
  def daily_limit_problem(later: false)
    limit = Ses::DailyLimit.for(self)
    people = remaining_recipient_count if limit
    limit.problem(people, later: later) if people
  end

  # For Ses::DailyLimit. SendCampaignJob keeps left_today while it sends.
  def still_to_send_today
    [remaining_recipient_count.to_i, (stats["left_today"] if spread_over_days?)].compact.min
  end

  # Spread over several days, with a part sent and the next one still to come.
  # A send that stopped for another reason says so in blocked_reason.
  def between_parts? = spread_over_days? && failed? && resume_at.present? && stats["blocked_reason"].blank?

  def send_due? = scheduled? && scheduled_for.present? && scheduled_for <= Time.current

  # Someone pressed Send. The campaign says so right away, so that putting it
  # back to draft before a worker gets to it still stops it. Pressing Send
  # twice doesn't put it at the back of the line. False when it can't be sent.
  # `spread`: over as many days as the AWS account needs.
  def send_now!(spread: false)
    # What the person was looking at. Under the lock the campaign is read
    # again, and a segment removed meanwhile must not mean "send to everyone".
    everyone = segment_id.nil?
    started = with_lock do
      next false unless sendable?
      update!(status: "scheduled", scheduled_for: send_due? ? scheduled_for : Time.current, all_subscribers_confirmed: everyone, spread_over_days: spread)
      true
    end
    SendCampaignJob.perform_later(id, from_scheduler: true) if started
    started
  end

  # Why a campaign wasn't scheduled: `problems` says what to fix.
  class NotScheduled < StandardError
    attr_reader :problems

    def initialize(*problems)
      @problems = problems
      super(problems.join(" "))
    end
  end

  DATE_PASSED = "That time has already passed. Pick a later one."
  NOBODY_CONFIRMED = "This campaign has no segment, so it would go to every subscribed contact, and nobody confirmed that."
  CHANGED_SINCE = "Someone changed this campaign's date or who it goes to since you opened the page. Check both, then schedule it again."

  # It goes out at `at`, by ScheduledCampaignDispatchJob. The page and the MCP
  # tool both come through here. `seen` is the segment and date that were on
  # the screen of the person who confirmed them. `spread`: over as many days as
  # the AWS account needs. Without it, one that is bigger than a day's limit
  # isn't scheduled.
  #
  # Raises NotScheduled, or RecordInvalid for one that has started.
  def schedule!(at:, all_subscribers:, spread: false, seen: nil)
    # Before the lock, because it renders the email. A change since then is
    # caught when the campaign starts.
    problems = CampaignSendCheck.new(self).problems
    raise NotScheduled.new(*problems) if problems.any?
    Ses::Pace.refresh(team) unless spread

    with_lock do
      raise NotScheduled, CHANGED_SINCE if seen && seen != {segment_id: segment_id, scheduled_for: scheduled_for&.to_i}
      raise NotScheduled, NOBODY_CONFIRMED if segment_id.nil? && !all_subscribers
      raise NotScheduled, DATE_PASSED if at <= Time.current
      too_big = daily_limit_problem(later: true) unless spread
      raise NotScheduled, too_big if too_big
      update!(status: "scheduled", scheduled_for: at, all_subscribers_confirmed: all_subscribers, spread_over_days: spread)
    end
  end

  # The person would rather not send it yet. False when it has already started.
  # A time that is still to come stays on the draft, so that it can be
  # scheduled again. The lock decides: it can pass while the page is open.
  def unschedule!(reason = nil)
    with_lock do
      next false unless scheduled?
      # Not validated: a campaign whose template is gone can't be valid.
      assign_attributes(status: "draft", scheduled_for: (scheduled_for unless reason || send_due?), unscheduled_reason: reason)
      save!(validate: false)
    end
  end

  # It was due and couldn't go out, so it's a draft again. Nobody may be
  # looking at its page then.
  def tell_admins_not_sent(due_at)
    reason = unscheduled_reason
    ActiveRecord.after_all_transactions_commit do
      team.memberships.where(platform_agent: [false, nil]).admins.filter_map(&:user).uniq.each do |user|
        CampaignMailer.not_sent(self, user, reason, due_at).deliver_later
      end
    end
  end

  # A stopped send that carries on by itself: see SendCampaignJob.
  def resume_due? = failed? && resume_at.present? && resume_at <= Time.current

  # Records why a resume can't go ahead yet. A send stuck in "sending" can't
  # be edited, so it becomes "failed" and its author can fix the email.
  # Returns false, changing nothing, when there is no longer a send to resume.
  def block_resume!(reason)
    with_lock do
      next false unless resumable?
      # Not validated: a campaign whose template is gone can't be valid, and
      # this is what tells its author.
      assign_attributes(status: "failed", resume_at: nil, stats: stats.merge("blocked_reason" => reason))
      save!(validate: false)
    end
  end

  # The person would rather decide for themselves. They can still press Resume.
  # False when the send has already carried on.
  def cancel_resume!
    with_lock do
      next false unless failed? && resume_at
      update_columns(resume_at: nil, updated_at: Time.current)
    end
  end

  # Everything outside the campaign that decides what goes out and to whom.
  # SendCampaignJob compares it before it lets a send carry on by itself.
  def made_of
    [email_template&.mjml_body, sender_address&.slice(:email, :name, :reply_to), segment&.definition,
      email_template_id, sender_address_id, segment_id]
  end

  # The same, short enough to keep in sending_version while a send is going.
  def made_of_version = Digest::SHA256.hexdigest(made_of.to_json)

  # For the template, sender and segment, when one of them changes.
  def self.cancel_automatic_resumes!
    where.not(resume_at: nil).update_all(resume_at: nil, updated_at: Time.current)
  end

  # Latest sign of life for an in-flight send: the newest Delivery row or
  # the campaign's own claim/update, whichever is later.
  def last_send_activity_at
    [deliveries.maximum(:created_at), updated_at].compact.max
  end

  # Everyone this campaign goes to: subscribed team subscribers without the
  # sample people, narrowed by the segment predicate when one is attached.
  # Raises Segment::InvalidPredicate for a bad predicate.
  def audience = in_segment(team.subscribers.subscribed.real_people)

  # The sample people it would have gone to if they were real, for the page to
  # say that they are left out.
  def samples_left_out
    # Not `subscribed` in SQL: that index is the slow way to five rows.
    in_segment(team.subscribers.samples).order(:id).select { it[:subscribed] }
  rescue Segment::InvalidPredicate, ActiveRecord::StatementInvalid
    []
  end

  # The audience minus anyone who already has a Delivery for this campaign
  # (sent, failed or suppressed). This is what a send or resume mails. A row
  # still `preparing` was left by a run that died before sending it.
  def unsent_audience
    audience.where.not(id: deliveries.where.not(status: "preparing").select(:subscriber_id))
  end

  # How many subscribers a resume would still mail. nil when the segment
  # predicate is invalid.
  def remaining_recipient_count
    unsent_audience.count
  rescue Segment::InvalidPredicate
    nil
  rescue ActiveRecord::StatementInvalid => e
    # The predicate again. A busy database is something else.
    raise unless segment_id && e.cause.is_a?(SQLite3::SQLException)
    nil
  end

  def valid_email_templates
    team.email_templates
  end

  def valid_segments
    team.segments
  end

  def valid_sender_addresses
    team.sender_addresses.where(verified: true)
  end

  # Count of subscribers who will actually receive this campaign when sent.
  # Mirrors the audience resolution in SendCampaignJob:
  #   - If a segment is attached, the segment's predicate narrows the base scope.
  #   - Otherwise, every subscribed team subscriber.
  #   - The sample people a new team starts with are never in it.
  # If the segment's predicate is invalid we surface nil; callers should treat
  # that as "we don't know" rather than a real zero.
  #
  # The same number as audience.count, which has to read every row to tell the
  # samples apart. The campaigns list asks this for each campaign.
  def recipient_count
    in_segment(team.subscribers.subscribed).count - samples_left_out.size
  rescue Segment::InvalidPredicate
    nil
  end

  # Renders the campaign body to HTML for an in-app preview. Uses the first
  # subscribed subscriber on the team as a stand-in so variable substitution
  # shows the user what a real recipient would see. If there are no
  # subscribed subscribers we build a transient placeholder subscriber so the
  # author can still see their work-in-progress design rendered. Returns nil
  # only if rendering blows up (bad MJML/markdown/template) so the view can
  # show a placeholder.
  def preview_html(for_subscriber: nil)
    subscriber = for_subscriber ||
      team.subscribers.subscribed.order(:id).first ||
      placeholder_preview_subscriber

    rendered = CampaignRenderer.new(campaign: self, subscriber: subscriber).call
    # Plain-text campaigns have no HTML part; wrap the rendered text in a <pre>
    # so the live-preview iframe shows exactly what subscribers will read,
    # whitespace and line breaks intact.
    return plain_text_preview_html(rendered.text) if plain_text_only?

    rendered.html
  rescue => _e
    nil
  end

  # Whether the markdown authoring path is in use. Drives the preview pipeline
  # + AI drafter output target.
  def markdown_body?
    body_markdown.present?
  end

  # The single "Format" control on the edit form folds the template choice and
  # the plain-text option into one select, so they can't contradict. Values:
  #   "plain_text" → pure text/plain (no template, no HTML, no tracking)
  #   ""           → no template (raw MJML / HTML body)
  #   "<id>"       → that EmailTemplate provides the header/footer chrome
  # The underlying columns (plain_text_only + email_template_id) stay the
  # source of truth — this is just a humane single-axis projection of them,
  # so the renderer, MCP tools, and API keep using the real attributes.
  def delivery_format
    return "plain_text" if plain_text_only?
    email_template_id&.to_s || ""
  end

  def delivery_format=(value)
    if value.to_s == "plain_text"
      self.plain_text_only = true
      self.email_template_id = nil
    else
      self.plain_text_only = false
      self.email_template_id = value.presence
    end
  end

  # How many emails the send counted, for a list. SES can confirm some of the
  # failed ones later, so only then are the rows counted too.
  def sent_count
    counted = stats["sent"] if stats.is_a?(Hash)
    return counted unless counted.is_a?(Integer) && stats["failed"].to_i.positive?
    [counted, deliveries.sent.count].max
  end

  # Aggregated per-recipient stats sourced from the Delivery table. This is
  # what the campaign show page renders into its stats card and what an
  # external dashboard or webhook payload should reach for. The previous
  # `Campaign#stats` JSON column tracks JOB progress (how many rows the
  # background send loop got through), not engagement — keep them separate.
  #
  # - `sent`: deliveries with a SES message id assigned (covers stub, real,
  #   delivered, bounced, complained — anything that left the queue with an id).
  # - `failed`: deliveries that never got a message id (render error / SES
  #   reject), distinct from `sent` so attempts add up to `sent + failed`.
  #
  # Opens + clicks are reported as HUMAN numbers first, with the machine
  # share alongside so nothing is hidden (see ClickEvent / OpenEvent for the
  # classification rules):
  #
  # - `clicked`: recipients with at least one human click.
  # - `clicks_total`: human clicks across all links.
  # - `clicked_automated`: recipients whose clicks were ALL machine traffic
  #   (scanners, honeypot hits) — they're not in `clicked`.
  # - `clicked_raw` / `clicks_total_raw`: the unfiltered Delivery counters,
  #   i.e. what this card showed before filtering existed.
  # - `opened`: recipients with a human open OR a human click (a click
  #   proves the email was opened even when images were blocked or Apple
  #   MPP hid the real open).
  # - `opened_automated`: recipients with only machine opens.
  # - `opened_raw`: the unfiltered first-pixel-fetch count.
  def delivery_stats
    rel = deliveries
    human_click_ids = click_events.links.human.select(:delivery_id)
    human_open_ids = open_events.human.select(:delivery_id)
    opened_ids = rel.where(id: human_open_ids).or(rel.where(id: human_click_ids))

    {
      sent: rel.sent.count,
      delivered: rel.delivered.count,
      opened: opened_ids.count,
      opened_automated: rel.where(id: open_events.select(:delivery_id))
        .where.not(id: opened_ids.select(:id)).count,
      opened_raw: rel.opened.count,
      clicked: rel.where(id: human_click_ids).count,
      clicks_total: click_events.links.human.count,
      clicked_automated: rel.where(id: click_events.select(:delivery_id))
        .where.not(id: human_click_ids).count,
      clicked_raw: rel.clicked.count,
      clicks_total_raw: rel.sum(:click_count),
      bounced: rel.bounced.count,
      complained: rel.complained.count,
      unsubscribed: rel.where.not(unsubscribed_at: nil).count,
      failed: rel.failed.count,
      # The part of `failed` that may have gone out after all: SES didn't answer.
      unconfirmed: rel.unconfirmed.count,
      # Not sent because the subscriber got a marketing email too recently
      # (the team's marketing send gap).
      skipped: rel.skipped.count,
      # Not sent because the address is on the team's suppression list.
      # These rows have no message id, so they are not in `sent` or `failed`.
      suppressed: rel.suppressed.count
    }
  end

  # Top clicked URLs for this campaign, aggregated from ClickEvent rows so
  # a recipient who clicked several links is credited on each one (the old
  # Delivery#last_clicked_url rollup could only attribute one).
  #
  #   - `unique_clicks`: distinct recipients with a human click on the URL.
  #   - `total_clicks`: human clicks on the URL.
  #   - `automated_clicks`: machine clicks on the URL (scanners etc.).
  #
  # Links that only machines clicked are still listed (with zero human
  # counts) so the scanner traffic is visible, sorted below the rest. The
  # honeypot link is never listed.
  #
  # Returns an Array of Hashes (NOT an AR relation) so callers can chain
  # `.first(25)`, `to_json`, CSV, etc. without surprising lazy reloads.
  def top_links(limit: 25)
    rows = click_events.links
      .where.not(url: nil)
      .group(:url)
      .pluck(
        :url,
        Arel.sql("COUNT(DISTINCT CASE WHEN click_events.automated = 0 THEN click_events.delivery_id END)"),
        Arel.sql("SUM(CASE WHEN click_events.automated = 0 THEN 1 ELSE 0 END)"),
        Arel.sql("SUM(CASE WHEN click_events.automated = 1 THEN 1 ELSE 0 END)")
      )

    rows
      .map { |url, unique_count, human_count, automated_count|
        {
          url: url,
          unique_clicks: unique_count.to_i,
          total_clicks: human_count.to_i,
          automated_clicks: automated_count.to_i
        }
      }
      .sort_by { |row| [-row[:total_clicks], -row[:unique_clicks], -row[:automated_clicks], row[:url]] }
      .first(limit)
  end

  # Opens-over-time bucketed for the engagement sparkline. Picks an hour
  # bucket when the campaign was sent recently (≤ 3 days ago) and a day
  # bucket otherwise; either way the series is capped at the first 7 days
  # post-send so a 6-month-old campaign doesn't produce a 180-bar chart.
  #
  # Returns an Array of [Time, Integer] tuples sorted ascending, with zero
  # entries filled in for empty buckets — so the SVG renderer can iterate
  # straight through without gap-handling. Returns [] when no opens have
  # landed yet (caller should hide the chart).
  def opens_over_time
    rel = deliveries.where.not(opened_at: nil)
    return [] unless rel.exists?

    anchor = sent_at || rel.minimum(:opened_at) || Time.current
    use_hourly = (Time.current - anchor) <= 3.days

    parse = ->(s) { Time.zone.parse(s) }
    if use_hourly
      bucket_size = 1.hour
      bucket_count = (7 * 24)
      sql_expr = "strftime('%Y-%m-%d %H:00:00', opened_at)"
    else
      bucket_size = 1.day
      bucket_count = 7
      sql_expr = "strftime('%Y-%m-%d 00:00:00', opened_at)"
    end

    raw = rel.group(Arel.sql(sql_expr)).count
    counts = raw.transform_keys(&parse)

    start = parse.call(
      if use_hourly
        anchor.utc.strftime("%Y-%m-%d %H:00:00")
      else
        anchor.utc.strftime("%Y-%m-%d 00:00:00")
      end
    )

    bucket_count.times.map { |i|
      t = start + (bucket_size * i)
      [t, counts[t].to_i]
    }
  end

  # In-memory subscriber used when there are no real subscribers yet — lets
  # authors see their work-in-progress preview before they've imported anyone.
  def placeholder_preview_subscriber
    Subscriber.new(
      team: team,
      email: "preview@example.com",
      name: "Preview Recipient",
      external_id: "preview",
      subscribed: true,
      custom_attributes: {}
    )
  end
  # 🚅 add methods above.

  private

  def in_segment(people) = segment.blank? ? people : segment.applies_to(people)

  def sender_address_belongs_to_team
    return if sender_address_id.blank?
    errors.add(:sender_address_id, :invalid) unless team.sender_addresses.exists?(id: sender_address_id)
  end

  # A step's backing campaign stays a backing campaign: scheduling or
  # sending it as a broadcast would mail its whole (nil = every subscriber)
  # segment. And a regular campaign can't be turned into one.
  def sequence_status_is_permanent
    return if new_record? || !will_save_change_to_status?
    return unless status_in_database == "sequence" || status == "sequence"
    errors.add(:status, "can't change for a sequence step's email")
  end

  # A step's columns are the source of truth for its email. An edit here
  # would be sent to enrolled subscribers while the step still shows the old
  # copy, and the next save of the step would undo it.
  def sequence_content_comes_from_step
    return unless status_in_database == "sequence"
    step = SequenceStep.find_by(campaign_id: id)
    return if step.nil?

    differs = step.campaign_content.any? { |name, value| attribute_changed?(name.to_s) && self[name] != value }
    errors.add(:base, "This email belongs to a sequence step. Edit the step instead.") if differs
  end

  def send_status_cannot_be_reopened
    return unless will_save_change_to_status?

    case status_in_database
    when "sent"
      errors.add(:status, "can't change after sending; create a new campaign to send it again")
    when "sending"
      errors.add(:status, "can't reopen a campaign while it's sending") unless status.in?(%w[sent failed])
    end
  end

  # What subscribers received is the record: reports, postmortems and the
  # version history all describe it. Once a campaign is sending or sent, its
  # content stays as it went out; send a new campaign to change it.
  SENT_CONTENT_ATTRIBUTES = %w[subject preheader body_markdown body_mjml body_blocks plain_text_only email_template_id].freeze
  # Who it goes to and who it's from can't change halfway either.
  SENDING_ATTRIBUTES = (SENT_CONTENT_ATTRIBUTES + %w[segment_id sender_address_id]).freeze

  def sent_content_is_permanent
    return unless SENDING_ATTRIBUTES.any? { |attr| will_save_change_to_attribute?(attr) }

    # Read again: it may have started since the page was opened.
    status_now = self.class.uncached { self.class.where(id: id).pick(:status) }
    fixed = {"sending" => SENDING_ATTRIBUTES, "sent" => SENT_CONTENT_ATTRIBUTES}.fetch(status_now, [])
    changed = fixed.select { |attr| will_save_change_to_attribute?(attr) }
    return if changed.empty?

    errors.add(:base, "#{changed.map { |attr| self.class.human_attribute_name(attr) }.to_sentence} can't change once a campaign is #{status_now}; create a new campaign instead")
  end

  EDITED_AFTER_SCHEDULING = "It was edited after it was scheduled, so it needs to be scheduled again."

  # A schedule approves the email as it was when it was scheduled. Changing
  # what it says, who gets it or who it is from sends it back to draft, so
  # the new version is approved by whoever schedules it again. A time that is
  # still ahead stays, so that's one step. Changing only the time keeps it
  # scheduled. The row is read again because it may have started, or even
  # finished, since this one was loaded.
  def return_edited_schedule_to_draft
    return unless status_in_database == "scheduled" && status == "scheduled"
    return unless SENDING_ATTRIBUTES.any? { |attr| will_save_change_to_attribute?(attr) }
    return unless self.class.uncached { self.class.scheduled.exists?(id) }

    self.status = "draft"
    # A past date that someone just typed is for picked_date_is_ahead to refuse.
    just_picked = date_picked_by_person && will_save_change_to_scheduled_for?
    self.scheduled_for = nil unless scheduled_for&.future? || just_picked
    self.unscheduled_reason = scheduled_for_in_database&.past? ? EDITED_WHILE_WAITING : EDITED_AFTER_SCHEDULING
  end

  # Someone is working on a stopped campaign, so it waits for them to press
  # Resume. SendCampaignJob only changes the columns listed here.
  def cancel_automatic_resume
    return if resume_at.nil? || (changed - %w[status stats resume_at sending_job_id sent_at updated_at]).empty?
    self.resume_at = nil
  end

  EDITED_WHILE_WAITING = "You edited this while it was waiting to go out, so it's a draft again. Press Send when it's ready."

  # A scheduled campaign whose time has come waits for its turn, and could
  # start halfway through someone's edits. Moving it to a later time is fine.
  # The row is read again because it may have started since this one was loaded.
  def stop_waiting_when_edited
    return unless status_in_database == "scheduled" && send_due? && scheduled_for_in_database&.past?
    return if (changed - %w[status scheduled_for all_subscribers_confirmed spread_over_days updated_at]).empty?
    return unless self.class.uncached { self.class.scheduled.exists?(id) }
    assign_attributes(status: "draft", scheduled_for: nil, unscheduled_reason: EDITED_WHILE_WAITING)
  end

  # A scheduled campaign without a date would never go out and never say so.
  # One that has started since it was loaded keeps the date it had.
  def draft_without_date
    return unless status_in_database == "scheduled" && scheduled? && scheduled_for.nil? && scheduled_for_in_database

    if self.class.uncached { self.class.scheduled.exists?(id) }
      self.status = "draft"
    else
      restore_scheduled_for!
    end
  end

  def picked_date_is_ahead
    return unless will_save_change_to_scheduled_for?

    if status_in_database.in?(%w[sending sent])
      errors.add(:base, "The date can't change once a campaign is #{status_in_database}.")
    elsif scheduled_for&.past?
      errors.add(:scheduled_for, "has already passed. Pick a later time, or clear it.")
    end
  end

  # The dispatcher's "why this didn't send" note only describes the draft it
  # left behind; drop it as soon as the campaign moves on.
  def clear_unscheduled_reason
    self.unscheduled_reason = nil if will_save_change_to_status? && status != "draft"
  end

  # Deleted with its step (SequenceStep belongs_to campaign, dependent:
  # :destroy), never on its own: the step would be left with nothing to send.
  def keep_while_step_exists
    return if destroyed_by_association
    return unless status == "sequence" && SequenceStep.exists?(campaign_id: id)
    errors.add(:base, "This email belongs to a sequence step. Remove the step instead.")
    throw :abort
  end

  def body_present_in_some_form
    return if body_blocks? || body_markdown.present? || body_mjml.present? || own_template_has_body?
    errors.add(:base, "Campaign needs a body (markdown), a raw MJML body, or an email template with body content.")
  end

  # Only the team's own template counts: an id from another team is for the
  # scope validation to refuse, and must not change what else is reported.
  def own_template_has_body?
    return false if email_template_id.blank?
    team.email_templates.where(id: email_template_id).where.not(mjml_body: [nil, ""]).exists?
  end

  # See the `before_validation` above — keeps plain-text campaigns from also
  # carrying a template, the contradictory state the unified Format control
  # is meant to make unrepresentable.
  def clear_template_when_plain_text
    self.email_template_id = nil if plain_text_only?
  end

  # Plain-text campaigns send `body_markdown` verbatim as the text body, so it
  # must be present — an MJML body or template can't stand in for it.
  def plain_text_requires_markdown_body
    return unless plain_text_only?
    return if body_markdown.present?
    errors.add(:base, "Plain-text campaigns need a plain-text body.")
  end

  # Checked by the same code as the editor, so nothing can be saved that the
  # editor would refuse. Blocks are a whole email: no template, not plain text.
  def body_blocks_are_valid
    return unless body_blocks?
    errors.add(:base, "A plain-text campaign can't also have blocks.") if plain_text_only?
    errors.add(:base, "A campaign made of blocks doesn't use a template.") if email_template_id
    errors.add(:base, "This campaign is made of blocks. Change its blocks, not its Markdown or MJML body.") if body_markdown.present? || body_mjml.present?
    return unless will_save_change_to_attribute?(:body_blocks)

    EmailBlocks.errors(self).first(5).each { |message| errors.add(:body_blocks, message) }
  rescue EmailBlocks::Error => e
    Rails.logger.error("[Campaign] blocks couldn't be checked: #{e.message}")
    errors.add(:body_blocks, "couldn't be checked just now. Try again in a minute.")
  end

  # Renders the plain-text body inside a <pre> for the in-app preview iframe.
  # Escapes the text so a stray "<" in the copy can't inject markup.
  def plain_text_preview_html(text)
    <<~HTML
      <pre style="font-family: ui-sans-serif, system-ui, sans-serif; font-size: 14px; line-height: 1.5; white-space: pre-wrap; word-break: break-word; margin: 0; padding: 16px; color: #111;">#{ERB::Util.html_escape(text)}</pre>
    HTML
  end

  # See EmailTemplate#assets_must_be_images_under_max_size — kept parallel.
  def assets_must_be_images_under_max_size
    return unless assets.attached?

    assets.each do |asset|
      blob = asset.blob
      content_type = blob.content_type.to_s
      unless content_type.start_with?("image/")
        errors.add(:assets, "must be an image (got #{content_type.presence || "unknown type"})")
      end

      if blob.byte_size > ASSET_MAX_BYTES
        size_mb = (ASSET_MAX_BYTES / 1.megabyte.to_f).round
        errors.add(:assets, "must be smaller than #{size_mb}MB")
      end
    end
  end
end
