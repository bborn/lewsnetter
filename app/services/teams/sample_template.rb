# frozen_string_literal: true

module Teams
  # The "Welcome (sample)" template every new team starts with.
  #
  # Until December 2026 it was a finished email with no {{body}}, so a campaign
  # that used it mailed the sample text above its own. Teams still have those
  # rows and we don't rewrite them: CampaignSendCheck refuses to send one that
  # was never edited, and its page offers to swap it for the MJML below.
  module SampleTemplate
    NAME = "Welcome (sample)"

    # Nothing here but what every email needs. Any words we put in this
    # template would go out in somebody's real campaign.
    MJML = <<~MJML
      <mjml>
        <mj-head>
          <mj-attributes>
            <mj-all font-family="-apple-system, system-ui, sans-serif" />
            <mj-text font-size="15px" color="#52525b" line-height="1.5" />
          </mj-attributes>
        </mj-head>
        <mj-body background-color="#fafafa">
          {{body}}
          <mj-section>
            <mj-column>
              <mj-text align="center" font-size="12px" color="#71717a">
                <a href="{{unsubscribe_url}}" style="color: #71717a;">Unsubscribe</a>
              </mj-text>
            </mj-column>
          </mj-section>
        </mj-body>
      </mjml>
    MJML

    # SHA-256 of each text-only version we seeded, with whitespace squished
    # (the web editor changes line endings).
    OLD_DIGESTS = %w[
      86a8cfad60c3b4a0260d7257da6a71de10a040d4902b79e0924e975967fad8f9
      bc6e17ad6d24c0955ee525ec8a33dda8b98e25feb9a7560578aec59068504631
    ].freeze

    module_function

    def untouched_old?(template)
      body = template&.mjml_body
      body.present? && OLD_DIGESTS.include?(Digest::SHA256.hexdigest(body.squish))
    end

    # False, changing nothing, when somebody has edited the template.
    def replace_old!(template)
      template.with_lock do
        next false unless untouched_old?(template)
        template.update!(mjml_body: MJML)
      end
    end
  end
end
