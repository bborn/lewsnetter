# A form's own pages, at /f/<slug>.
#
# A stranger gets the same answer for every address, so nothing here may look
# an address up: `create` checks how it is written, saves a row and starts
# SignupJob, which does the rest. The limits count tries, and never say which
# address was tried.
class Signups::PagesController < Signups::BaseController
  # An office or an event is one visitor, so there is room for a few people.
  TRIES = 20
  TRIES_WITHIN = 10.minutes
  TRIES_A_DAY = 150
  # Nobody reads a form and fills it in faster. A page left open gets a new stamp.
  TOO_FAST = 2.seconds
  STAMP_LASTS = 1.day
  FORWARD_WITHIN = 10.minutes
  # The hidden field that only machines fill in. Browsers know names like
  # "website" and would fill those in for a person.
  TRAP = :notes_2

  before_action :find_form
  before_action :must_be_open, only: %i[show create]
  # The day first: past it, nothing more is counted or stored for the visitor.
  rate_limit to: TRIES_A_DAY, within: 1.day, by: -> { client_ip_bucket }, name: "day", only: :create, with: -> { too_many_tries }
  rate_limit to: TRIES, within: TRIES_WITHIN, by: -> { "#{@form.id}:#{client_ip_bucket}" }, name: "form", only: :create, with: -> { too_many_tries }

  helper_method :stamp, :trap

  def show
    return redirect_to(@form.url, allow_other_host: true) if belongs_on_own_host?
    @signup = @form.signups.new
    count_view
  end

  # The picture in pasted code, which counts how often the form is seen there.
  # The same answer whether it counted or not.
  def seen
    count_view if @form.open?
    send_data Tracking::OpensController::TRANSPARENT_GIF, type: "image/gif", disposition: "inline"
  end

  def create
    return finish if params[TRAP].present?

    # Code on the owner's site can't have a stamp: it's the same for everybody,
    # for as long as it's there. Its note says which words were read.
    @read = Signups::Embed.words(params[:embed], @form) unless params[:stamp]
    @signup = @form.signups.new(typed)
    @again = stamp_problem unless @read
    return render(:show, status: :unprocessable_content) if @again || !@signup.valid?(:typed)
    return busy if @form.full?

    # Decided from the form alone, never from who it is.
    at_once = @form.adds_at_once?
    checked_first = at_once && Signups::BotCheck.on?
    @signup.checked_at = Time.current if at_once && !checked_first
    @signup.save!
    return go_to("/f/#{@form.slug}/check?for=#{@signup.generate_token_for(:check)}") if checked_first

    start_job(@signup)
    at_once ? go_to("/f/#{@form.slug}/welcome?go=#{self.class.forward_token(@form)}&at_once=1") : finish
  end

  # On to the check for bots, at the app's own address. A page in between,
  # because the policy here stops a form that ends up on another host.
  def check
    @check = "#{Signups::BotCheck.origin}/check/#{params[:for]}" if params[:for].to_s.match?(/\A[\w=-]{1,1000}\z/)
    page_missing unless @check
  end

  def sent
  end

  # Where the confirmation button leads, and a form without one. A form can send people on to a page of
  # the owner's. From here and not from the button itself, because the policy
  # on these pages stops a form that ends up on another site. Only right after
  # the button: a bare link to this page forwards nobody.
  def welcome
    # Everybody reads it, because the page can't say who has been here before.
    @at_once = params[:at_once].present?
    @forward = @form.redirect_url if @form.redirect_url && forward_verifier.verified(params[:go].to_s) == @form.id
  end

  def style
    response.set_header("Cache-Control", "public, max-age=300")
    render plain: look.css, content_type: "text/css"
  end

  def logo
    logo = Signups::Logo.for(@form.team)
    return head(:not_found) unless logo

    response.set_header("Cache-Control", "public, max-age=#{1.week.to_i}")
    response.set_header("ETag", %("#{logo.version}"))
    return head(:not_modified) if request.headers["If-None-Match"].to_s.include?(logo.version)

    send_data logo.blob.download, type: logo.blob.content_type, disposition: "inline"
  rescue ActiveStorage::FileNotFoundError
    response.delete_header("Cache-Control")
    head :not_found
  end

  def self.forward_token(form)
    Rails.application.message_verifier(:signup_forward).generate(form.id, expires_in: FORWARD_WITHIN)
  end

  private

  # Browsers also load pages nobody has asked for yet.
  def count_view
    return if request.head? || "#{request.headers["Sec-Purpose"]} #{request.headers["Purpose"]}".include?("prefetch")

    SignupFormDay.saw(@form, visitor: client_ip_bucket, user_agent: request.user_agent.to_s.scrub(""))
  end

  # A draft was never on the web, so it doesn't exist for anybody else.
  def find_form
    @form = SignupForm.includes(team: :ses_configuration).find_by(slug: params[:slug])
    @form = nil if @form && (@form.draft? || !here?(@form))
    page_missing unless @form
  end

  def must_be_open
    render :closed, status: :not_found unless @form.open?
  end

  # A page strangers made shouldn't be on the host people sign in to when the
  # team has one of its own. A post still works there, for forms already pasted.
  def belongs_on_own_host?
    AllowedHosts.on? && request.get_header(AllowedHosts::LINK_HOST_TEAMS).nil? &&
      ![request.host, UnsubscribeUrlHelper.host_for(team: nil)].include?(@form.host)
  end

  def typed
    sent = params[:fields].is_a?(ActionController::Parameters) ? params[:fields] : {}
    {
      team: @form.team,
      email: Signup.tidy(params[:email]),
      first_name: (Signup.tidy(params[:first_name]).presence if @form.ask_first_name?),
      fields: @form.questions.to_h { [it.key, it.read(sent[it.key])] }.compact,
      wording: @read || @form.wording,
      source_host: source_host,
      ip: client_ip,
      user_agent: request.user_agent.to_s.scrub("").first(300),
      next_try_at: Signup::JOB_LOST_AFTER.from_now
    }
  end

  # The site the form was on, never the page.
  def source_host
    URI.parse(request.headers["Origin"].presence || request.referer.to_s).host&.first(253)
  rescue URI::InvalidURIError
    nil
  end

  # Says when the page was made and with which words, so the consent we save is
  # what the person read. A page shown again keeps its stamp, or somebody who
  # presses the button again at once would be too fast each time.
  def stamp
    return params[:stamp] if @stamp_holds
    # Somebody who comes from pasted code has filled it in already, and only has
    # something to put right.
    made_at = @read ? TOO_FAST.ago : Time.current
    stamp_verifier.generate([@form.id, words_digest, made_at.to_i], expires_in: STAMP_LASTS)
  end

  def stamp_problem
    form_id, words, made_at = stamp_verifier.verified(params[:stamp].to_s)
    @stamp_holds = form_id == @form.id && words == words_digest
    if form_id != @form.id || made_at > TOO_FAST.ago.to_i
      "Please press the button once more."
    elsif words != words_digest
      "This form has just changed. Have a look, then press the button again."
    end
  end

  def words_digest = Digest::SHA256.hexdigest([@form.wording, @form.extra_fields, @form.first_name_required].to_json).first(16)

  def stamp_verifier = Rails.application.message_verifier(:signup_page)

  def forward_verifier = Rails.application.message_verifier(:signup_forward)

  def trap = TRAP

  # The row is saved. If the queue is busy, SignupUpkeepJob finds it.
  def start_job(signup)
    SignupJob.perform_later(signup.id)
  rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError => e
    Rails.logger.error("[Signups] couldn't start the job for signup=#{signup.id}: #{e.message}")
  end

  def finish = go_to("/f/#{@form.slug}/sent")

  def too_many_tries
    render :too_many, status: :too_many_requests
  end

  def busy
    @form.tell_admins_it_is_full
    render :busy, status: :too_many_requests
  end
end
