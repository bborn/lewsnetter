# One email in a Sequence. The step's own columns (subject, preheader, body,
# template) are the source of truth; after every save they are copied onto a
# hidden backing Campaign (status "sequence") that SesSender sends from, so
# Deliveries, SES webhooks, open/click tracking, unsubscribe links and
# Campaign#delivery_stats all work for sequence emails unchanged.
class SequenceStep < ApplicationRecord
  # 🚅 add concerns above.

  # Form-facing delay: "wait 3 days" instead of 4320 minutes. Setting both
  # writes delay_minutes before validation.
  DELAY_UNITS = {"minutes" => 1, "hours" => 60, "days" => 1440}.freeze
  # A step action fires when the subscriber hits the sequence goal, or
  # clicks a link in this step's email, any time before the next step (or
  # the end of the sequence). It can tag them, exit them, or both.
  ACTION_TRIGGERS = %w[goal click].freeze
  attr_writer :delay_amount, :delay_unit
  # 🚅 add attribute accessors above.

  belongs_to :sequence, inverse_of: :steps
  belongs_to :email_template, optional: true
  belongs_to :skip_segment, class_name: "Segment", optional: true
  belongs_to :campaign, optional: true, dependent: :destroy
  # 🚅 add belongs_to associations above.

  # Destroyed, not nullified: the backing campaign (destroyed right after)
  # takes these rows with it anyway, and nullifying first would turn a
  # re-entered subscriber's repeat rows into broadcast duplicates that the
  # unique deliveries(campaign_id, subscriber_id) index rejects.
  has_many :deliveries, dependent: :destroy
  # 🚅 add has_many associations above.

  # 🚅 add has_one associations above.

  # 🚅 add scopes above.

  validates :subject, presence: true
  validates :body_markdown, presence: true
  validates :delay_minutes, numericality: {only_integer: true, greater_than_or_equal_to: 0}
  validates :delay_minutes, numericality: {less_than_or_equal_to: Sequence::MAX_WAIT_MINUTES, message: "can't be more than 100 years"}, if: -> { delay_minutes.is_a?(Integer) }
  validates :email_template, scope: true
  validates :skip_segment, scope: true
  validates :action_trigger, inclusion: {in: ACTION_TRIGGERS}, allow_nil: true
  validate :action_is_complete
  # 🚅 add validations above.

  before_validation :assign_position, on: :create
  before_validation :apply_delay_amount
  before_validation :normalize_action
  before_save :clear_sending_blocked_reason
  after_save :sync_backing_campaign
  before_destroy :shift_later_enrollments
  # 🚅 add callbacks above.

  delegate :team, to: :sequence
  # 🚅 add delegations above.

  def valid_email_templates = team.email_templates
  def valid_skip_segments = team.segments

  # 0-based index within the sequence — what SequenceEnrollment#current_step
  # points at.
  def index
    sequence.steps.index(self)
  end

  def delivery_stats
    return Campaign.new.delivery_stats if campaign.nil?
    campaign.delivery_stats
  end

  # Largest unit that divides the delay evenly.
  def delay_unit
    return @delay_unit if DELAY_UNITS.key?(@delay_unit)
    minutes = delay_minutes.to_i
    return "minutes" if minutes.zero?
    DELAY_UNITS.keys.rfind { |unit| (minutes % DELAY_UNITS[unit]).zero? }
  end

  def delay_amount
    return @delay_amount if @delay_amount
    delay_minutes.to_i / DELAY_UNITS[delay_unit]
  end

  def action? = action_trigger.present?

  # Did the subscriber do what this step's action waits for, since `since`
  # (when the step was sent)?
  def action_fired?(subscriber, since:)
    case action_trigger
    when "goal"
      sequence.goal_reached?(subscriber, since: since)
    when "click"
      return false if campaign_id.nil?
      ClickEvent.human.links.joins(:delivery)
        .where(deliveries: {campaign_id: campaign_id, subscriber_id: subscriber.id})
        .where("deliveries.created_at >= ?", since)
        .exists?
    else
      false
    end
  end

  # What the backing campaign sends. Campaign rejects edits that differ.
  def campaign_content
    {
      subject: subject,
      preheader: preheader,
      body_markdown: body_markdown,
      body_mjml: nil,
      email_template_id: email_template_id,
      # No template = a plain-text email (Campaign needs one or the other).
      plain_text_only: email_template_id.nil?,
      segment_id: nil,
      sender_address_id: sequence.sender_address_id
    }
  end

  # 🚅 add methods above.

  private

  # Enrollments point at steps by 0-based index. Removing a step shifts the
  # later ones down by one, so pull the pointers of anyone past it back too
  # (anyone waiting on this step now waits on the next). Finished
  # enrollments shift too, so an exit stays on the step it left from.
  def shift_later_enrollments
    removed = index
    return if removed.nil?
    enrollments = SequenceEnrollment.where(sequence_id: sequence_id)
    enrollments.where("current_step > ?", removed).update_all("current_step = current_step - 1")
    active = enrollments.where(state: "active")
    # A pending action belongs to the step that set it: drop it with the
    # step, and re-point the ones set by later steps.
    active.where(pending_action_step: removed)
      .update_all(pending_action_step: nil, pending_action_since: nil)
    active.where("pending_action_step > ?", removed)
      .update_all("pending_action_step = pending_action_step - 1")
  end

  def normalize_action
    self.action_trigger = action_trigger.presence
    self.action_tag = action_tag.to_s.strip.presence
    self.sent_tag = sent_tag.to_s.strip.presence
    self.action_exit = false if action_trigger.nil?
    self.action_tag = nil if action_trigger.nil?
  end

  def action_is_complete
    return if action_trigger.nil?
    if action_tag.nil? && !action_exit
      errors.add(:action_trigger, "needs a tag to add or an exit")
    end
    if action_trigger == "goal" && !sequence&.goal?
      errors.add(:action_trigger, "needs a goal on the sequence")
    end
  end

  def apply_delay_amount
    return if @delay_amount.nil? || @delay_amount.to_s.strip.empty?
    unit = DELAY_UNITS.fetch(delay_unit, 1)
    self.delay_minutes = Integer(@delay_amount.to_s, 10, exception: false)&.*(unit) || -1
  end

  # The reason was about the email as it was. If the new one has a problem
  # too, the next try says so.
  def clear_sending_blocked_reason
    self.sending_blocked_reason = nil if (changed & %w[subject preheader body_markdown email_template_id]).any?
  end

  def assign_position
    return if position.to_i > 0
    self.position = (sequence.steps.maximum(:position) || 0) + 1
  end

  def sync_backing_campaign
    attrs = {team: sequence.team, status: "sequence", **campaign_content}
    if campaign
      campaign.update!(attrs)
    else
      backing = Campaign.create!(attrs)
      update_column(:campaign_id, backing.id)
      association(:campaign).target = backing
    end
  end
end
