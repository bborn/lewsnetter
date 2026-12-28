# What has to be true before a campaign or sequence step goes to subscribers:
# the team can send at all, and a marketing email has an unsubscribe link and
# a postal address (CAN-SPAM, and the bulk sender rules at Gmail and Yahoo).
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
  NO_UNSUBSCRIBE_LINK = "This email has no unsubscribe link. Add one to the template or the body. " \
    "Markdown: [Unsubscribe]({{unsubscribe_url}}). MJML: <a href=\"{{unsubscribe_url}}\">Unsubscribe</a>. " \
    "Plain text: {{unsubscribe_url}}."
  NO_POSTAL_ADDRESS = "This email has no postal address, which US law (CAN-SPAM) requires. " \
    "Save your address under Email Sending and it will be added to every marketing email."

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
    [self.class.team_problem(@campaign.team), *content_problems].compact
  end

  # Nil when the campaign can go out.
  def problem
    problems.join(" ").presence
  end

  # An email that can't be rendered isn't judged here: the send records the
  # render error for each recipient.
  def content_problems
    return [] unless @campaign.marketing?

    rendered = CampaignRenderer.new(campaign: @campaign, subscriber: sample_subscriber).call
    self.class.content_problems(@campaign, rendered)
  rescue => e
    Rails.logger.warn("[CampaignSendCheck] campaign=#{@campaign.id} couldn't be checked: #{e.class}: #{e.message}")
    []
  end

  private

  def sample_subscriber
    next_recipient || @campaign.team.subscribers.subscribed.order(:id).first || @campaign.placeholder_preview_subscriber
  end

  def next_recipient
    @campaign.unsent_audience.order(:id).first unless @campaign.sequence?
  rescue Segment::InvalidPredicate, ActiveRecord::StatementInvalid
    nil
  end
end
