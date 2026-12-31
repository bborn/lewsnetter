# What has to be true before a campaign or sequence step goes to subscribers:
# the team can send at all, the campaign has a sender and a template, and a
# marketing email has an unsubscribe link and a postal address (CAN-SPAM, and
# the bulk sender rules at Gmail and Yahoo) and isn't our sample template's text.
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
  NOT_PAID = "Sending needs a paid subscription, and this team doesn't have one right now. " \
    "Check Billing, then send again."
  NO_UNSUBSCRIBE_LINK = "This email has no unsubscribe link. Add a link to {{unsubscribe_url}} in the template's " \
    "footer, or put {{unsubscribe_url}} in the body of a plain-text email."
  NO_POSTAL_ADDRESS = "This email has no postal address, which US law requires. Save yours under " \
    "Email Sending and it will be added to every marketing email."
  NO_SENDER = "This campaign has no sender address. Edit the campaign and choose who it's from, then send again."
  NO_SEQUENCE_SENDER = "This sequence has no sender address. Edit the sequence and choose who it's from."
  NO_TEST_SENDER = "Add a sender address and confirm it, then send the test again."
  NO_FOOTER = "This email has no Footer block, which holds the unsubscribe link and your postal address. " \
    "Add one, then send again."
  FOOTER_LOST = "The footer's unsubscribe link and postal address don't show in the finished email. " \
    "Check the merge tags around the Footer block, then send again."
  NOT_RENDERED = "This email couldn't be put together for a test recipient, so it wasn't sent. " \
    "Simplify the formatting or merge tags you changed last, then send again."
  NO_TEMPLATE = "This campaign has no email template, so it can't be built. Choose one, or make it a plain-text email, then send again."
  TOO_MUCH_WORK = "#{LimitedLiquid::MESSAGE} Simplify them, then send again."
  TOO_DEEP = "#{CampaignRenderer::TOO_DEEP} Simplify the formatting, then send again."
  TOO_LONG = "#{CampaignRenderer::TOO_LONG} Make it shorter, then send again."
  # An email made of blocks that failed in some other way.
  class NotRendered < StandardError
    def initialize(message = NOT_RENDERED) = super
  end
  # What one person's own details can cause.
  MAYBE_ONE_PERSON = [LimitedLiquid::TooMuchWork, CampaignRenderer::TooDeep, CampaignRenderer::TooLong,
    MjmlCompiler::TooLarge, EmailBlocks::Worker::TooSlow, NotRendered].freeze
  # How many more people to try when an email can't be built for the first one,
  # and the seconds after which no new one is started. The email is only held
  # back when all of them were tried.
  MORE_PEOPLE = 3
  MORE_SECONDS = 10
  COMPILER_DOWN = "This email couldn't be prepared just now, so it wasn't sent. Try again in a few minutes."

  class << self
    # Without SES, SesSender only pretends to send. That is for development
    # and tests; anywhere else it would report emails that never went out.
    def pretend_sends_allowed?
      Rails.env.local?
    end

    def team_problem(team)
      return NOT_PAID unless team.sending_paid_for?
      NO_SES unless ses_ready?(team)
    end

    def ses_ready?(team) = pretend_sends_allowed? || !!team.ses_configuration&.configured?

    # The one the renderer and the Footer block print.
    def saved_address(campaign) = campaign.team.ses_configuration&.physical_postal_address

    # SES needs a From address, so without one every recipient would fail.
    def sender_problem(campaign)
      return if campaign.sender_address
      campaign.sequence? ? NO_SEQUENCE_SENDER : NO_SENDER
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

    # The editor's own "stop" checks. Agents write blocks without the editor.
    def unfinished_blocks(campaign)
      return [] unless campaign.body_blocks?

      EmailBlocks.compile(campaign).checks.filter_map do |check|
        next if check["level"] != "stop" || check["legal"]
        "#{check["title"]}#{" (block #{check["id"]})" if check["id"]}. #{check["detail"]}".strip
      end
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
      when CampaignRenderer::TooLong then TOO_LONG
      else error.message
      end
    end

    # `rendered` is a CampaignRenderer::Result. Its text part holds every
    # visible word and link of the HTML, so hidden links don't count.
    def content_problems(campaign, rendered)
      problems = unfinished_blocks(campaign)
      return problems unless campaign.marketing?
      return problems.concat(footer_problems(campaign, rendered)) if campaign.body_blocks?

      text = rendered.text.to_s
      problems << NO_UNSUBSCRIBE_LINK unless text.include?(rendered.unsubscribe_url)
      # A saved address is added by the renderer, so this only finds nothing
      # when none is saved and the email doesn't carry its own.
      shown = PostalAddress.include?(text, saved_address(campaign)) || PostalAddress.us_address?(text)
      problems << NO_POSTAL_ADDRESS unless shown
      problems
    end

    private

    # The Footer block is the one place where the link and address are known to
    # be visible: anywhere else the author chose the color. So this looks for
    # that link, with this person's address in it, in the email as it goes out.
    def footer_problems(campaign, rendered)
      return [NO_FOOTER] unless EmailBlocks.footer?(campaign.body_blocks)
      return [NO_POSTAL_ADDRESS] if saved_address(campaign).blank?

      shown = Nokogiri::HTML5(rendered.html, max_tree_depth: -1).css("a.footer-link").any? do |link|
        # The address is on a line of its own. The words of the next line could
        # change how it reads.
        link["href"] == rendered.unsubscribe_url &&
          link.parent.xpath("./text()").any? { |line| PostalAddress.include?(line.text, saved_address(campaign)) }
      end
      shown ? [] : [FOOTER_LOST]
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

  # A Markdown or MJML email that can't be rendered isn't judged here: the send
  # records the render error for each recipient. One whose merge tags do too
  # much work is, because it would hold up the queue for every recipient in
  # turn. So is one nested too deeply, too large or too slow to build, and any
  # email made of blocks. If only the first recipient's own details cause it,
  # only their email fails, so it has to happen for someone with no details
  # too, or for the next few people as well.
  def content_problems
    return [] unless @campaign.marketing? || @campaign.body_blocks?
    return [EmailTemplateCheck::OLD_SAMPLE] if Teams::SampleTemplate.untouched_old?(EmailTemplateCheck.template_for(@campaign))

    begin
      problems_for
    rescue *MAYBE_ONE_PERSON => e
      problems = problems_for(@campaign.placeholder_preview_subscriber)
      (problems.empty? && nobody_gets_it?) ? what_to_fix(e) : problems
    end
  rescue *MAYBE_ONE_PERSON => e
    what_to_fix(e)
  end

  private

  def what_to_fix(error)
    # The blocks alone may be too long already, which is one of their own checks.
    problems = error.is_a?(CampaignRenderer::TooLong) ? self.class.unfinished_blocks(@campaign) : []
    problems << self.class.what_to_fix(error) if problems.none? { |problem| problem.start_with?("Too long for Gmail", "Gmail will cut") }
    problems
  end

  # Someone with no details can get an email that fails for everyone on the
  # list: a long story each of them has, say. Then it would end as "sent" with
  # nobody mailed. Once someone has got it, it isn't everyone.
  def nobody_gets_it?
    return false if recipients.empty? || @campaign.deliveries.may_have_arrived.exists?

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    recipients.drop(1).all? do |person|
      next false if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > MORE_SECONDS
      problems_for(person)
      false
    rescue *MAYBE_ONE_PERSON
      true
    end
  end

  def problems_for(subscriber = nil)
    rendered = render(subscriber)
    raise NotRendered if rendered.nil? && @campaign.body_blocks?
    rendered ? self.class.content_problems(@campaign, rendered) : []
  end

  # Finding the first recipient can fail too, so that happens in here.
  def render(subscriber)
    CampaignRenderer.new(campaign: @campaign, subscriber: subscriber || sample_subscriber, for_send: true).call
  rescue *MAYBE_ONE_PERSON
    raise
  rescue => e
    Rails.logger.warn("[CampaignSendCheck] campaign=#{@campaign.id} couldn't be rendered: #{e.class}: #{e.message}")
    nil
  end

  def sample_subscriber
    recipients.first || @campaign.team.subscribers.subscribed.order(:id).first || @campaign.placeholder_preview_subscriber
  end

  # The first people who would get it.
  def recipients
    @recipients ||= @campaign.sequence? ? [] : @campaign.unsent_audience.order(:id).limit(1 + MORE_PEOPLE).to_a
  rescue Segment::InvalidPredicate, ActiveRecord::StatementInvalid
    @recipients = []
  end
end
