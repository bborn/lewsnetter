# What a template's author should know before a campaign uses it. Nothing here
# stops a send: CampaignSendCheck decides that.
class EmailTemplateCheck
  WHERE_BODY_GOES = "Put {{body}} directly inside <mj-body>, on its own line between your <mj-section> blocks, not inside " \
    "an mj-section, mj-column, mj-text or mj-raw. The campaign's text arrives as its own <mj-section>."
  NO_BODY = "This template has no {{body}}, so the campaign's text is added at the very end, below everything in the " \
    "template. #{WHERE_BODY_GOES}"
  STRAY_TAGS = "MJML tags such as <mj-section> are left in the finished email. #{WHERE_BODY_GOES}"
  BODY_NOT_SHOWN = "The campaign's text doesn't show up in the finished email. #{WHERE_BODY_GOES}"
  NOT_COMPILED = "This template can't be turned into an email, so every email that uses it would fail. Check that the " \
    "MJML is valid. #{WHERE_BODY_GOES}"
  OLD_SAMPLE = "This is still the sample template, and its sample text would go out in your email. " \
    "Replace the sample text with your own design first."

  # {{body}}, {{ body }}, {{- body | raw -}}
  BODY_TAG = /\{\{-?\s*body\s*(?:\|[^}]*)?-?\}\}/

  SAMPLE_BODY_LINE = "This is sample body content"
  SAMPLE_BODY = <<~MD
    ## Section heading

    #{SAMPLE_BODY_LINE} so you can see how the template chrome wraps a
    campaign. The real campaign body goes here when this template is used.

    - Lists render in the template's body font
    - **Bold**, *italic*, and [links](https://example.com) get the chrome's typography

    [Sample call to action →](https://example.com)
  MD

  class << self
    # The template whose design this campaign goes out in, if any. Mirrors
    # CampaignRenderer: Markdown always goes into the template, and a raw MJML
    # body replaces it.
    def template_for(campaign)
      return if campaign.plain_text_only? || campaign.body_blocks?
      return if campaign.body_markdown.blank? && campaign.body_mjml.present?
      campaign.email_template
    end

    # For a campaign's page and the MCP campaign tools. Doesn't render.
    def campaign_warnings(campaign)
      template = template_for(campaign)
      return [] if template.nil?
      return [OLD_SAMPLE] if Teams::SampleTemplate.untouched_old?(template)
      (campaign.body_markdown.present? && !body_tag?(template)) ? [NO_BODY] : []
    end

    def body_tag?(template) = template.mjml_body.to_s.match?(BODY_TAG)
  end

  def initialize(template)
    @template = template
  end

  # Everything that can be told without rendering.
  def quick_warnings
    return [OLD_SAMPLE] if Teams::SampleTemplate.untouched_old?(@template)
    return [] if @template.mjml_body.blank? || self.class.body_tag?(@template)
    [NO_BODY]
  end

  # `html` is the template rendered with SAMPLE_BODY as the campaign's text,
  # nil when that failed.
  def warnings(html = render)
    return [] if @template.mjml_body.blank?
    quick_warnings + rendered_warnings(html)
  end

  private

  def rendered_warnings(html)
    return [NOT_COMPILED] if html.blank?

    # Parsed, so MJML that is only commented out doesn't count.
    doc = Nokogiri::HTML5(html)
    return [STRAY_TAGS] if doc.css("*").any? { |element| element.name.start_with?("mj-") }
    doc.text.include?(SAMPLE_BODY_LINE) ? [] : [BODY_NOT_SHOWN]
  end

  def render
    campaign = Campaign.new(team: @template.team, email_template: @template, subject: "Preview",
      body_markdown: SAMPLE_BODY, status: "draft")
    CampaignRenderer.new(campaign: campaign, subscriber: campaign.placeholder_preview_subscriber).call.html
  rescue => e
    Rails.logger.info("[EmailTemplateCheck] template=#{@template.id} couldn't be rendered: #{e.class}: #{e.message}")
    nil
  end
end
