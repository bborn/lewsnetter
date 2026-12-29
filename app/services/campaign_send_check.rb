# What has to be true before a campaign or sequence step goes to subscribers:
# the team can send at all, and a marketing email has an unsubscribe link and
# a postal address (CAN-SPAM, and the bulk sender rules at Gmail and Yahoo).
# An email made of blocks also has to be finished: no empty image, no button
# without a link.
#
# Two callers use the same rules:
#   - Before a send starts (the Send and Resume buttons, the MCP send, resume
#     and schedule tools, SendCampaignJob, activating a sequence): `problems`
#     renders the email for one recipient and lists what to fix.
#   - SesSender, for every email it renders: `content_problems`.
#
# A sequence marked transactional is exempt from the unsubscribe and address
# rules.
class CampaignSendCheck
  NO_SES = "Email sending isn't set up for this team, so nothing can be sent. " \
    "Connect Amazon SES under Email Sending, then send again."
  NO_UNSUBSCRIBE_LINK = "This email has no unsubscribe link. Add a link to {{unsubscribe_url}} in the template's " \
    "footer, or put {{unsubscribe_url}} in the body of a plain-text email."
  NO_POSTAL_ADDRESS = "This email has no postal address, which US law requires. Save yours under " \
    "Email Sending and it will be added to every marketing email."
  NO_FOOTER = "This email has no Footer block, which holds the unsubscribe link and your postal address. " \
    "Add one, then send again."
  NOT_RENDERED = "This email couldn't be put together for a test recipient, so it wasn't sent. " \
    "Simplify the formatting or merge tags you changed last, then send again."
  COMPILER_DOWN = "This email couldn't be prepared just now, so it wasn't sent. Try again in a few minutes."

  class << self
    # Without SES, SesSender only pretends to send. That is for development
    # and tests; anywhere else it would report emails that never went out.
    def pretend_sends_allowed?
      Rails.env.local?
    end

    def team_problem(team)
      return if pretend_sends_allowed? || team.ses_configuration&.configured?
      NO_SES
    end

    # Blocks are compiled once for everyone, so if that fails nobody can get
    # the email. SesSender asks before each batch, so a send stops and can be
    # resumed instead of failing for each person.
    def blocks_problem(campaign)
      return unless campaign.body_blocks?
      EmailBlocks.compile(campaign)
      nil
    rescue EmailBlocks::Worker::Unavailable => e
      Rails.logger.error("[CampaignSendCheck] campaign=#{campaign.id}: #{e.message}")
      COMPILER_DOWN
    rescue EmailBlocks::Error => e
      "This email's blocks have a problem: #{e.message}"
    end

    # The editor's own "stop" checks. Agents write blocks without the editor.
    def unfinished_blocks(campaign)
      return [] unless campaign.body_blocks?

      EmailBlocks.compile(campaign).checks.filter_map do |check|
        next if check["level"] != "stop" || check["legal"]
        "#{check["title"]}#{" (block #{check["id"]})" if check["id"]}. #{check["detail"]}"
      end
    end

    # `rendered` is a CampaignRenderer::Result. Its text part holds every
    # visible word and link of the HTML, so hidden links don't count.
    def content_problems(campaign, rendered)
      problems = unfinished_blocks(campaign)
      return problems unless campaign.marketing?
      # The Footer block is the one place where the link and address are known
      # to be visible: anywhere else the author chose the color.
      return problems << NO_FOOTER if campaign.body_blocks? && !EmailBlocks.footer?(campaign.body_blocks)

      text = rendered.text.to_s
      problems << NO_UNSUBSCRIBE_LINK unless text.include?(rendered.unsubscribe_url)
      # A saved address is added by the renderer, so this only finds nothing
      # when none is saved and the email doesn't carry its own.
      saved = campaign.team.ses_configuration&.physical_postal_address
      shown = PostalAddress.include?(text, saved)
      shown ||= PostalAddress.us_address?(text) unless campaign.body_blocks?
      problems << NO_POSTAL_ADDRESS unless shown
      problems
    end
  end

  def initialize(campaign)
    @campaign = campaign
  end

  # Messages saying what to fix. Empty when the campaign can go out.
  def problems
    blocks_problem = self.class.blocks_problem(@campaign)
    [self.class.team_problem(@campaign.team), blocks_problem, *(content_problems unless blocks_problem)].compact
  end

  # Nil when the campaign can go out.
  def problem
    problems.join(" ").presence
  end

  # A Markdown or MJML email that can't be rendered isn't judged here: the send
  # records the render error for each recipient. One whose merge tags do too much work is,
  # because it would hold up the queue for every recipient in turn.
  def content_problems
    return [] unless @campaign.marketing? || @campaign.body_blocks?

    rendered = render
    return self.class.content_problems(@campaign, rendered) if rendered
    @campaign.body_blocks? ? [NOT_RENDERED] : []
  rescue LimitedLiquid::TooMuchWork => e
    ["#{e.message} Simplify them, then send again."]
  end

  private

  def render
    CampaignRenderer.new(campaign: @campaign, subscriber: sample_subscriber).call
  rescue LimitedLiquid::TooMuchWork
    raise
  rescue => e
    Rails.logger.warn("[CampaignSendCheck] campaign=#{@campaign.id} couldn't be rendered: #{e.class}: #{e.message}")
    nil
  end

  def sample_subscriber
    next_recipient || @campaign.team.subscribers.subscribed.order(:id).first || @campaign.placeholder_preview_subscriber
  end

  def next_recipient
    @campaign.unsent_audience.order(:id).first unless @campaign.sequence?
  rescue Segment::InvalidPredicate, ActiveRecord::StatementInvalid
    nil
  end
end
