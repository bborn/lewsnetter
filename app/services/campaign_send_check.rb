# What has to be true before a campaign or sequence step goes to subscribers:
# the team can send at all, the campaign has a sender and a template, and a
# marketing email has an unsubscribe link and a postal address (CAN-SPAM, and
# the bulk sender rules at Gmail and Yahoo) and isn't our sample template's text.
#
# Two callers use the same rules:
#   - Before a send starts (the Send and Resume buttons, the MCP send, resume
#     and schedule tools, SendCampaignJob, activating a sequence): `problems`
#     renders the email for one recipient and lists what to fix.
#   - SesSender, for every email it renders: `content_problems`.
#
# A sequence marked transactional is exempt from the content rules.
class CampaignSendCheck
  NO_SES = "Email sending isn't set up for this team, so nothing can be sent. " \
    "Connect Amazon SES under Email Sending, then send again."
  NOT_PAID = "Sending needs a paid subscription, and this team doesn't have one right now. " \
    "Check Billing, then send again."
  NO_UNSUBSCRIBE_LINK = "This email has no unsubscribe link. Add a link to {{unsubscribe_url}} in the template's " \
    "footer, or put {{unsubscribe_url}} in the body of a plain-text email."
  NO_POSTAL_ADDRESS = "This email has no postal address, which US law requires. Save yours under " \
    "Email Sending and it will be added to every marketing email."
  NO_SENDER = "This campaign has no sender address. Edit the campaign and choose who it's from, then send again."
  NO_TEMPLATE = "This campaign has no email template, so it can't be built. Choose one, or make it a plain-text email, then send again."
  TOO_MUCH_WORK = "#{LimitedLiquid::MESSAGE} Simplify them, then send again."
  TOO_DEEP = "#{CampaignRenderer::TOO_DEEP} Simplify the formatting, then send again."
  # What one person's own details can cause.
  MAYBE_ONE_PERSON = [LimitedLiquid::TooMuchWork, CampaignRenderer::TooDeep, MjmlCompiler::TooLarge, EmailBlocks::Worker::TooSlow].freeze
  COMPILER_DOWN = "This email couldn't be prepared just now, so it wasn't sent. Try again in a few minutes."

  class << self
    # Without SES, SesSender only pretends to send. That is for development
    # and tests; anywhere else it would report emails that never went out.
    def pretend_sends_allowed?
      Rails.env.local?
    end

    def team_problem(team)
      return NOT_PAID unless team.sending_paid_for?
      return if pretend_sends_allowed? || team.ses_configuration&.configured?
      NO_SES
    end

    # SES needs a From address, so without one every recipient would fail.
    def sender_problem(campaign)
      NO_SENDER if campaign.sender_address.nil?
    end

    # Deleting a template leaves the campaigns that used it. Without this
    # check each person would fail in turn, and the campaign would end as
    # "sent" with nobody mailed.
    def template_problem(campaign)
      return if campaign.plain_text_only? || campaign.body_blocks? || campaign.email_template&.mjml_body.present?
      NO_TEMPLATE if campaign.body_markdown.present? || campaign.body_mjml.blank?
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
    rescue EmailBlocks::Worker::TooSlow => e
      e.message
    rescue EmailBlocks::Error => e
      "This email's blocks have a problem: #{e.message}"
    end

    # For when one person's email couldn't be built: why nobody's can, or nil
    # when it is only theirs. Builds it for someone with no details.
    def build_problem(campaign)
      CampaignRenderer.new(campaign: campaign, subscriber: campaign.placeholder_preview_subscriber).call
      nil
    rescue EmailBlocks::Worker::Unavailable => e
      Rails.logger.error("[CampaignSendCheck] campaign=#{campaign.id}: #{e.message}")
      COMPILER_DOWN
    rescue *MAYBE_ONE_PERSON => e
      what_to_fix(e)
    rescue => e
      Rails.logger.warn("[CampaignSendCheck] campaign=#{campaign.id} couldn't be rendered: #{e.class}: #{e.message}")
      nil
    end

    def what_to_fix(error)
      case error
      when LimitedLiquid::TooMuchWork then TOO_MUCH_WORK
      when CampaignRenderer::TooDeep then TOO_DEEP
      else error.message
      end
    end

    # `rendered` is a CampaignRenderer::Result. Its text part holds every
    # visible word and link of the HTML, so hidden links don't count.
    def content_problems(campaign, rendered)
      return [] unless campaign.marketing?

      text = rendered.text.to_s
      problems = []
      problems << NO_UNSUBSCRIBE_LINK unless text.include?(rendered.unsubscribe_url)
      # A saved address is added by the renderer, so this only finds nothing
      # when none is saved and the email doesn't carry its own.
      saved = campaign.team.ses_configuration&.physical_postal_address
      problems << NO_POSTAL_ADDRESS unless PostalAddress.include?(text, saved) || PostalAddress.us_address?(text)
      problems
    end
  end

  def initialize(campaign)
    @campaign = campaign
  end

  # Messages saying what to fix. Empty when the campaign can go out.
  def problems
    blocks_problem = self.class.blocks_problem(@campaign)
    template_problem = self.class.template_problem(@campaign)
    [self.class.team_problem(@campaign.team), self.class.sender_problem(@campaign), template_problem, blocks_problem,
      *(content_problems unless blocks_problem || template_problem)].compact
  end

  # Nil when the campaign can go out.
  def problem
    problems.join(" ").presence
  end

  # What a test send reports: everything but the team's own setup.
  def email_problems
    [self.class.sender_problem(@campaign), self.class.template_problem(@campaign), *content_problems].compact
  end

  # An email that can't be rendered isn't judged here: the send records the
  # render error for each recipient. One whose merge tags do too much work is,
  # because it would hold up the queue for every recipient in turn. So is one
  # nested too deeply, too large or too slow to build. If only the first
  # recipient's own details cause it, only their email fails, so it has to
  # happen for someone with no details too.
  def content_problems
    return [] unless @campaign.marketing?
    return [EmailTemplateCheck::OLD_SAMPLE] if Teams::SampleTemplate.untouched_old?(EmailTemplateCheck.template_for(@campaign))

    begin
      problems_for
    rescue *MAYBE_ONE_PERSON
      problems_for(@campaign.placeholder_preview_subscriber)
    end
  rescue *MAYBE_ONE_PERSON => e
    [self.class.what_to_fix(e)]
  end

  private

  def problems_for(subscriber = nil)
    rendered = render(subscriber)
    rendered ? self.class.content_problems(@campaign, rendered) : []
  end

  # Finding the first recipient can fail too, so that happens in here.
  def render(subscriber)
    CampaignRenderer.new(campaign: @campaign, subscriber: subscriber || sample_subscriber).call
  rescue *MAYBE_ONE_PERSON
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
