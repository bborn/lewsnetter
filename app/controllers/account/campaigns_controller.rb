class Account::CampaignsController < Account::ApplicationController
  account_load_and_authorize_resource :campaign,
    through: :team,
    through_association: :campaigns,
    member_actions: [:send_now, :resume_send, :cancel_resume, :schedule, :unschedule, :test_send, :preview_as, :preview_frame, :destroy_asset, :upload_asset]

  # GET /account/teams/:team_id/campaigns
  # GET /account/teams/:team_id/campaigns.json
  def index
    # Default index order: most-recently-touched first. Sent campaigns bubble
    # up at send-time (`status`/`sent_at` writes bump `updated_at`), drafts
    # bubble up when edited. Resource loader leaves @campaigns unordered, so
    # without this the list comes back in `id ASC` — random-feeling once you
    # have more than a handful of campaigns.
    @campaigns = @campaigns.visible.order(updated_at: :desc)
    delegate_json_to_api
  end

  # GET /account/campaigns/:id
  # GET /account/campaigns/:id.json
  def show
    delegate_json_to_api
  end

  # GET /account/teams/:team_id/campaigns/new
  def new
  end

  # GET /account/campaigns/:id/edit
  #
  # For an email made of blocks this is only the audience, sender and schedule.
  # The email itself is edited in Account::Campaigns::EditorsController.
  def edit
  end

  # POST /account/teams/:team_id/campaigns
  # POST /account/teams/:team_id/campaigns.json
  def create
    @campaign.date_picked_by_person = true
    unsaved = unsaved_key

    respond_to do |format|
      if @campaign.save
        format.html { redirect_to [:account, @campaign], notice: I18n.t("campaigns.notifications.created"), flash: {forget_unsaved_campaign: unsaved} }
        format.json { render :show, status: :created, location: [:account, @campaign] }
      else
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @campaign.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /account/campaigns/:id
  # PATCH/PUT /account/campaigns/:id.json
  def update
    was_scheduled = nil
    # Read again under the lock, because the campaign can start or be moved by
    # someone else in the meantime.
    saved = @campaign.reload.with_lock do
      was_scheduled = @campaign.scheduled?
      @campaign.date_picked_by_person = true
      @campaign.update(changed_params)
    end

    respond_to do |format|
      if saved
        notice = if was_scheduled && @campaign.draft?
          "Saved. This campaign is a draft again, so it won't go out until you schedule or send it."
        else
          I18n.t("campaigns.notifications.updated")
        end
        format.html { redirect_to [:account, @campaign], notice: notice, flash: {forget_unsaved_campaign: unsaved_key} }
        format.json { render :show, status: :ok, location: [:account, @campaign] }
      else
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @campaign.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /account/campaigns/:id
  # DELETE /account/campaigns/:id.json
  def destroy
    unsaved = unsaved_key

    respond_to do |format|
      if @campaign.destroy
        format.html { redirect_to [:account, @team, :campaigns], notice: I18n.t("campaigns.notifications.destroyed"), flash: {forget_unsaved_campaign: unsaved} }
        format.json { head :no_content }
      else
        format.html { redirect_to [:account, @campaign], alert: @campaign.errors.full_messages.to_sentence }
        format.json { render json: @campaign.errors, status: :unprocessable_entity }
      end
    end
  end

  # POST /account/campaigns/:id/upload_asset
  #
  # Drag-and-drop / paste image upload from the markdown editor. Accepts a
  # single multipart `file`. Instead of attaching to the campaign's `assets`
  # collection (whose blob lifecycle is ORM-coupled and gets purged on
  # record destroy — breaking already-sent emails), we create a standalone
  # EmailImage record. The returned `url` is the permanent /e/:id redirect
  # route (see EmailImage#public_url + EmailImagesController) on the team's
  # branded email host, so it outlives the campaign. Returns JSON
  # { url, name, asset_id } so the JS controller can splice `![name](url)`
  # into the markdown body at the cursor.
  def upload_asset
    file = params[:file]
    if file.blank?
      render json: {error: "No file provided"}, status: :unprocessable_entity
      return
    end

    unless file.content_type.to_s.start_with?("image/")
      render json: {error: "Only image files are allowed."}, status: :unprocessable_entity
      return
    end

    if file.size > Campaign::ASSET_MAX_BYTES
      max_mb = (Campaign::ASSET_MAX_BYTES / 1.megabyte.to_f).round
      render json: {error: "Image is too large. Max #{max_mb}MB."}, status: :unprocessable_entity
      return
    end

    email_image = @campaign.team.email_images.new(
      content_type: file.content_type,
      byte_size: file.size,
      original_filename: file.original_filename
    )
    email_image.file.attach(file)

    unless email_image.save
      render json: {error: email_image.errors.full_messages.to_sentence.presence || "Upload failed"},
        status: :unprocessable_entity
      return
    end

    blob = email_image.file.blob

    render json: {
      url: email_image.public_url,
      name: blob.filename.to_s,
      asset_id: email_image.id
    }
  rescue => e
    Rails.logger.error("upload_asset failed: #{e.class}: #{e.message}")
    render json: {error: "Upload failed"}, status: :unprocessable_entity
  end

  # DELETE /account/campaigns/:id/assets/:asset_id
  #
  # Removes a single ActiveStorage attachment from this campaign. See
  # Account::EmailTemplatesController#destroy_asset for the rationale.
  def destroy_asset
    attachment = @campaign.assets.attachments.find_by(id: params[:asset_id])
    if attachment
      attachment.purge_later
      redirect_to [:edit, :account, @campaign], notice: "Asset removed."
    else
      redirect_to [:edit, :account, @campaign], alert: "Asset not found."
    end
  end

  # POST /account/campaigns/:id/send_now
  #
  # Gated on Campaign#sendable? so we don't allow a re-send of a campaign
  # that's already in flight, completed, or failed. The job itself sets
  # `sent_at` + `status = 'sent'` on success.
  # `spread_over_days`: as much a day as the AWS account may send.
  def send_now
    spread = params[:spread_over_days].present?
    return if @campaign.sendable? && (refuse_unsendable! || refuse_too_big!(spread: spread))

    if @campaign.send_now!(spread: spread)
      redirect_to [:account, @campaign], notice: "Campaign queued for sending."
    else
      redirect_to [:account, @campaign], alert: "Only draft or scheduled campaigns can be sent."
    end
  rescue ActiveRecord::RecordInvalid => e
    redirect_to [:account, @campaign], alert: "Not sent. #{e.record.errors.full_messages.to_sentence}"
  end

  # POST /account/campaigns/:id/resume_send
  #
  # Picks up a failed send, or one stuck in "sending" after its worker died.
  # SendCampaignJob only mails subscribers without a Delivery for this
  # campaign, so nobody already sent to gets it twice.
  def resume_send
    if @campaign.resumable?
      spread = params[:spread_over_days].present? || @campaign.spread_over_days?
      return if refuse_unsendable!(resume: true) || refuse_too_big!(spread: spread)
      confirm_audience!
      @campaign.update_column(:spread_over_days, spread)
      SendCampaignJob.perform_later(@campaign.id, resume: true)
      redirect_to [:account, @campaign], notice: "Resuming the send. Only subscribers who haven't received this campaign will get it."
    else
      redirect_to [:account, @campaign], alert: "Only a failed send, or one that has stopped making progress, can be resumed."
    end
  end

  # POST /account/campaigns/:id/cancel_resume
  #
  # Keeps a stopped send from carrying on by itself at resume_at.
  def cancel_resume
    if @campaign.cancel_resume!
      redirect_to [:account, @campaign], notice: "This send won't carry on by itself. Press Resume when you want it to."
    else
      redirect_to [:account, @campaign], alert: "This send isn't waiting to carry on, so there was nothing to cancel."
    end
  end

  # POST /account/campaigns/:id/schedule
  #
  # The form sends the date and segment that were on the page, because those
  # are what the person confirmed. `spread_over_days` as in send_now.
  def schedule
    at = Time.iso8601(params[:at].to_s)
    segment_id = params[:segment_id].presence&.to_i
    @campaign.schedule!(at: at, all_subscribers: segment_id.nil?, spread: params[:spread_over_days].present?, seen: {segment_id: segment_id, scheduled_for: at.to_i})
    redirect_to [:account, @campaign], notice: "Scheduled for #{person_time.long(at)}, #{person_time.zone.name}."
  rescue Campaign::NotScheduled => e
    redirect_to [:account, @campaign], alert: "Not scheduled. #{e.message}"
  rescue ActiveRecord::RecordInvalid => e
    redirect_to [:account, @campaign], alert: "Not scheduled. #{e.record.errors.full_messages.to_sentence}"
  rescue ArgumentError
    head :bad_request
  end

  # POST /account/campaigns/:id/unschedule
  #
  # Back to draft, for a campaign that hasn't started yet.
  def unschedule
    if @campaign.unschedule!
      redirect_to [:account, @campaign], notice: "This campaign is a draft again. It won't go out until you send or schedule it."
    else
      redirect_to [:account, @campaign], alert: "This campaign isn't waiting to go out, so there was nothing to cancel."
    end
  end

  # GET  /account/campaigns/:id/preview_frame
  # POST /account/campaigns/:id/preview_frame
  #
  # Returns the rendered HTML preview of the campaign, suitable for embedding
  # in an iframe on the edit form.
  #
  # GET renders the *persisted* campaign state, for opening the preview on its
  # own. The editor's iframe only uses POST.
  #
  # POST accepts the *in-memory* form values from the editor
  # (body_markdown, body_mjml, subject, preheader, email_template_id) and
  # renders without saving, so authors see their changes live without
  # round-tripping through update. Body is read as either JSON or
  # form-encoded, so the live editor can post JSON directly.
  #
  # The render result is bare email HTML — the iframe owns chrome via
  # `srcdoc` (POST) or its standard sandbox (GET). On any render failure we
  # serve a minimal error page so the iframe shows the user *why* rather than
  # 500ing or going blank.
  def preview_frame
    response.headers["X-Frame-Options"] = "SAMEORIGIN"
    # The iframe's sandbox doesn't apply when this URL is opened on its own, so
    # send the same sandbox: subscriber values in the email could carry scripts.
    response.headers["Content-Security-Policy"] = "sandbox allow-same-origin; frame-ancestors 'self'"

    html = if request.post?
      preview_html_for_in_memory_changes
    else
      @campaign.preview_html
    end

    if html.present?
      render html: html.html_safe, layout: false, content_type: "text/html"
    else
      render html: preview_error_html.html_safe, layout: false, content_type: "text/html"
    end
  end

  # POST /account/campaigns/:id/test_send
  #
  # Sends a single rendered copy of the campaign to the current user using the
  # same render pipeline as a real send (MJML → HTML → premailer-inlined +
  # variable substitution). What lands in the inbox is exactly what subscribers
  # would see. Bypasses segment + subscribed checks; never transitions the
  # campaign status; never records anything in stats. Subject is prefixed
  # [TEST] so a stray test in your inbox is obvious.
  def test_send
    fake_subscriber = Subscriber.new(
      team: @campaign.team,
      email: current_user.email,
      name: [current_user.first_name, current_user.last_name].compact.join(" "),
      external_id: "test-#{current_user.id}",
      subscribed: true,
      custom_attributes: {}
    )

    original_subject = @campaign.subject
    @campaign.subject = "[TEST] #{original_subject}"

    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [fake_subscriber])

      sent = result.failed.empty? && result.message_ids.any?
      message = sent ? with_content_problems("Test email sent to #{current_user.email}.") : "Test send failed: #{send_failure_reason(result)}"

      respond_to do |format|
        format.html { redirect_to [:account, @campaign], (sent ? :notice : :alert) => message }
        # The block editor stays open and shows the message itself.
        format.json { render json: {message: message}, status: sent ? :ok : :unprocessable_entity }
      end
    ensure
      @campaign.subject = original_subject
    end
  end

  # POST /account/campaigns/:id/preview_as
  #
  # Render the campaign with a real subscriber's data substituted in (so the
  # author can verify {{first_name}}, {{custom.plan}}, etc.), then deliver
  # the rendered email to the AUTHOR's inbox — not the subscriber's. Lets
  # you eyeball "how does this look for a paid brand customer" without
  # actually mailing them.
  #
  # Lookup order: subscriber by email (any capitals), then by external_id.
  # If you pass `id`, that wins.
  def preview_as
    lookup = params[:preview_as].to_s.strip
    if lookup.blank?
      redirect_to([:account, @campaign], alert: "Enter an email address or external ID to preview as.") and return
    end

    target = @campaign.team.subscribers.find_by_email(lookup) ||
      @campaign.team.subscribers.find_by(external_id: lookup)

    unless target
      redirect_to([:account, @campaign], alert: "No subscriber found matching '#{lookup}'.") and return
    end

    # Keep this subscriber unsaved for the preview unsubscribe URL.
    # Its email is used for delivery and suppression.
    preview_subscriber = Subscriber.new(
      team: target.team,
      company: target.company,
      email: current_user.email,
      name: target.name,
      subscribed: true,
      custom_attributes: target.custom_attributes || {}
    )

    original_subject = @campaign.subject
    @campaign.subject = "[PREVIEW AS #{target.email}] #{original_subject}"

    begin
      result = SesSender.send_bulk(campaign: @campaign, subscribers: [preview_subscriber], preview_identity: target)

      if result.failed.empty? && result.message_ids.any?
        redirect_to [:account, @campaign],
          notice: "Preview rendered as #{target.email}, sent to your inbox (#{current_user.email})."
      else
        redirect_to [:account, @campaign], alert: "Preview send failed: #{send_failure_reason(result)}"
      end
    ensure
      @campaign.subject = original_subject
    end
  end

  private

  # Which text the browser kept for this campaign's form.
  def unsaved_key = helpers.unsaved_campaign_key(@campaign, @team)

  # Why a one-off send to the current user didn't go out. SesSender tags
  # render errors with a `render_failed:` prefix for internal logging; that
  # prefix shouldn't leak into the UI flash. A suppressed address isn't a
  # failure, so it's reported separately.
  def send_failure_reason(result)
    if (raw_error = result.failed.first&.dig(:error))
      raw_error.to_s.sub(/\A(?:render_failed|send_failed):\s*/, "")
    elsif result.suppressed.any?
      "#{current_user.email} is on this team's suppression list."
    elsif result.refusal
      result.refusal
    else
      "Unknown error"
    end
  end

  # Redirects with what to fix and returns true when this campaign can't go
  # to subscribers yet. SendCampaignJob checks again when it starts.
  def refuse_unsendable!(resume: false)
    problem = CampaignSendCheck.new(@campaign).problem
    return false if problem.nil?

    @campaign.block_resume!(problem) if resume
    redirect_to [:account, @campaign], alert: "Not sent. #{problem}"
    true
  end

  # More people than the AWS account may still send to today. The page then
  # says so, and offers to spread it.
  def refuse_too_big!(spread:)
    return false if spread

    Ses::Pace.refresh(@campaign.team)
    problem = @campaign.daily_limit_problem
    return false if problem.nil?

    # The page of a campaign scheduled for later is about that day.
    details = problem if @campaign.scheduled? && !@campaign.send_due?
    redirect_to [:account, @campaign], alert: ["Not sent. This is more than your AWS account can send right now.", details].compact.join(" ")
    true
  end

  # A test send isn't blocked, but it says what would block the real one.
  def with_content_problems(notice)
    problems = CampaignSendCheck.new(@campaign).email_problems
    return notice if problems.empty?

    "#{notice} Fix this before you send it to subscribers: #{problems.join(" ")}"
  end

  # The Send and Resume buttons confirm the recipient count before posting,
  # so the click is the all-subscribers confirmation for a segment-less
  # campaign. Recorded for SendCampaignJob, which re-checks it at claim.
  def confirm_audience!
    @campaign.update_column(:all_subscribers_confirmed, @campaign.segment_id.nil?)
  end

  if defined?(Api::V1::ApplicationController)
    include strong_parameters_from_api
  end

  def process_params(strong_params)
    if strong_params.key?(:scheduled_for)
      strong_params[:scheduled_for] = person_time.parse(strong_params[:scheduled_for].to_s)
    end
    # 🚅 super scaffolding will insert processing for new fields above this line.
  rescue ArgumentError
    raise ActionController::BadRequest, "scheduled_for isn't a date"
  end

  def person_time = PersonTime.new(user: current_user, team: @campaign&.team || @team || current_team)

  # The form sends every field along, and not quite as it was saved: nothing
  # as "", other line endings, a date without its seconds. What nobody changed
  # is left out, because editing the email of a scheduled campaign makes it a
  # draft and changing only its date doesn't.
  def changed_params
    typed = params.require(:campaign)[:scheduled_for].to_s
    date_left_alone = typed == person_time.input_value(@campaign.scheduled_for).to_s
    campaign_params.reject do |name, value|
      next date_left_alone if name == "scheduled_for"
      value.is_a?(String) && @campaign.has_attribute?(name) && value.gsub(/\r\n?/, "\n") == @campaign[name].to_s.gsub(/\r\n?/, "\n")
    end
  end

  # Renders the campaign with the in-memory form values applied, without
  # persisting anything. Uses the existing preview_html pipeline so the output
  # matches what a real send would render.
  def preview_html_for_in_memory_changes
    overrides = preview_overrides_params

    # We mutate attributes in-memory and call preview_html, then roll back so
    # ActiveRecord stays clean. We deliberately do NOT `assign_attributes`
    # email_template_id without reloading the association — Rails caches the
    # belongs_to lookup until the FK changes, but to be safe we explicitly
    # nil the loaded association before reading the new template.
    original = {
      body_markdown: @campaign.body_markdown,
      body_mjml: @campaign.body_mjml,
      subject: @campaign.subject,
      preheader: @campaign.preheader,
      email_template_id: @campaign.email_template_id,
      plain_text_only: @campaign.plain_text_only
    }

    begin
      @campaign.body_markdown = overrides[:body_markdown] if overrides.key?(:body_markdown)
      @campaign.body_mjml = overrides[:body_mjml] if overrides.key?(:body_mjml)
      @campaign.subject = overrides[:subject] if overrides.key?(:subject)
      @campaign.preheader = overrides[:preheader] if overrides.key?(:preheader)
      if overrides.key?(:delivery_format)
        # delivery_format= sets BOTH plain_text_only and email_template_id, so
        # the preview reflects a switch to plain text (or to a template) live,
        # before save. Bust the belongs_to cache so the new FK is re-loaded.
        @campaign.delivery_format = overrides[:delivery_format]
        @campaign.association(:email_template).reset
        # The id comes straight from the request, and nothing here saves, so
        # the model's scope validation never runs: check the team ourselves.
        if @campaign.email_template_id && !@campaign.valid_email_templates.exists?(id: @campaign.email_template_id)
          raise ActiveRecord::RecordNotFound
        end
      end

      @campaign.preview_html
    ensure
      original.each { |k, v| @campaign.send("#{k}=", v) }
      # Clear the cached belongs_to association so the FK we just restored is
      # re-loaded on next access. Setting `email_template = nil` here would
      # ALSO null the restored FK; use the association handle instead.
      @campaign.association(:email_template).reset
    end
  end

  # Reads preview overrides from JSON body (preferred by the live editor) or
  # form-encoded params. Blank values pass through so callers can clear a
  # field for the preview.
  def preview_overrides_params
    json_body = nil
    if request.content_type.to_s.start_with?("application/json")
      raw = request.raw_post
      if raw.present?
        json_body = begin
          JSON.parse(raw)
        rescue JSON::ParserError
          nil
        end
      end
    end

    src = json_body.is_a?(Hash) ? json_body : params.to_unsafe_h

    {}.tap do |h|
      %w[body_markdown body_mjml subject preheader delivery_format].each do |key|
        h[key.to_sym] = src[key].to_s if src.key?(key)
      end
    end
  end

  def preview_error_html
    <<~HTML
      <!DOCTYPE html>
      <html>
        <head>
          <meta charset="utf-8">
          <title>Preview unavailable</title>
          <style>
            body { font-family: ui-sans-serif, system-ui, sans-serif; padding: 24px; color: #92400e; background: #fffbeb; }
            h1 { font-size: 16px; margin: 0 0 8px; }
            p { font-size: 14px; margin: 0; }
          </style>
        </head>
        <body>
          <h1>Preview could not be rendered.</h1>
          <p>Check that the campaign has a body (markdown or MJML) and a valid email template. Save your changes and click Refresh preview to retry.</p>
        </body>
      </html>
    HTML
  end
end
