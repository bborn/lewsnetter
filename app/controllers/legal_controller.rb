# Public legal pages — Privacy, Terms, DPA, Acceptable Use. Mounted at
# top-level routes (/privacy, /terms, etc.) so they're linkable from the
# landing page footer + reachable without authentication.
#
# These are static-content pages but rendered through Rails (instead of
# pre-built HTML) so we can interpolate the canonical hostname, contact
# email, last-updated date, and any future per-environment values without
# regenerating files.
class LegalController < Public::ApplicationController
  LAST_UPDATED = "December 30, 2026".freeze
  AUP_LAST_UPDATED = "May 16, 2026".freeze

  def privacy
    render_legal_page
  end

  def terms
    render_legal_page
  end

  def dpa
    render_legal_page
  end

  def acceptable_use
    render_legal_page(last_updated: AUP_LAST_UPDATED)
  end

  private

  def render_legal_page(last_updated: LAST_UPDATED)
    @last_updated = last_updated
    # Operator must set these env vars per-deployment — the legal pages
    # need a real, working mailbox for GDPR / DMCA / abuse reports.
    # Defaults are the hosted-Lewsnetter values; self-hosters override.
    @contact_email = ENV.fetch("LEWSNETTER_LEGAL_EMAIL", "legal@lewsnetter.dev")
    @abuse_email = ENV.fetch("LEWSNETTER_ABUSE_EMAIL", "abuse@lewsnetter.dev")
    # The brand, used in page titles. The agreements name the legal company
    # that runs the instance, which is the brand unless set.
    @company_name = ENV.fetch("LEWSNETTER_COMPANY", "Lewsnetter")
    @legal_entity = ENV["LEWSNETTER_LEGAL_ENTITY"].presence || @company_name
    @legal_address = ENV["LEWSNETTER_LEGAL_ADDRESS"].presence
    load_optional_processors
  end

  # The pages list an outside service only when this instance is set up to
  # send it something.
  def load_optional_processors
    llm = Llm::Configuration.current
    limited = llm.ai_limited? || Team.where.not(ai_monthly_limit: nil).exists?
    @own_ai_key = limited || AI::Key.exists?
    @ai_features = llm.anthropic? || AI::Key.exists?
    @ai_gateway = llm.anthropic? && llm.cloudflare_gateway?
    @error_tracking_location = sentry_location
    @account_mail_location = ses_location
    @bot_check = Signups::BotCheck.on?
    @ai_pack = (AI::Pack.for_sale if limited)
    @uploads_on_r2 = Rails.application.config.active_storage.service == :amazon
  end

  # nil unless errors go to Sentry's own service. The DSN's host says which
  # region stores them.
  def sentry_location
    host = URI.parse(ENV["SENTRY_DSN"].to_s).host.to_s
    return unless host.end_with?(".sentry.io")

    host.end_with?(".de.sentry.io") ? "European Union" : "USA"
  rescue URI::InvalidURIError
    nil
  end

  # nil unless our own account mail goes through Amazon SES.
  def ses_location
    return unless ActionMailer::Base.delivery_method == :ses_v2

    region = ActionMailer::Base.ses_v2_settings[:region].to_s
    region.start_with?("us-") ? "USA" : "AWS #{region}"
  end
end
