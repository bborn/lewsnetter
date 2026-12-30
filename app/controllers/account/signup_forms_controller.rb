# The owner's pages for sign-up forms: the list, and one page to set a form up,
# see it and publish it. Like SequencesController: for people who manage the
# team, and a 404 while the team's switch is off.
#
# What strangers see is Signups::PagesController.
class Account::SignupFormsController < Account::ApplicationController
  include SendsCsv

  before_action :load_team_and_form
  before_action { authorize! :manage, @team }
  before_action { raise ActionController::RoutingError, "Not Found" unless @team.signup_forms_enabled? }

  # GET /account/teams/:team_id/signup_forms
  def index
    @signup_forms = @team.signup_forms.includes(:sequence).order(updated_at: :desc, id: :desc).to_a
    @last_signups = Signup.where(signup_form: @signup_forms).group(:signup_form_id).maximum(:created_at)
    @numbers = Signups::Numbers.new(@signup_forms)
  end

  # GET /account/teams/:team_id/signup_forms/new
  def new
    @signup_form = @team.signup_forms.new
  end

  # POST /account/teams/:team_id/signup_forms
  def create
    @signup_form = @team.signup_forms.new(params.require(:signup_form).permit(:name, :headline))
    @signup_form.sender_address = @team.sender_addresses.where(verified: true).order(:id).first
    if @signup_form.save
      redirect_to edit_account_signup_form_path(@signup_form)
    else
      render :new, status: :unprocessable_content
    end
  end

  # A reload after a mistake was sent back ends up here.
  def show = redirect_to(edit_account_signup_form_path(@signup_form))

  # GET /account/signup_forms/:id/edit
  def edit
  end

  # Every button at the top of the page saves first, then does its own thing.
  # PATCH /account/signup_forms/:id
  def update
    @signup_form.assign_attributes(form_params)
    return render(:edit, status: :unprocessable_content) unless @signup_form.save

    case params[:then]
    when "publish" then publish
    when "close" then close
    when "test" then send_test
    when "confirmation_on", "confirmation_off" then set_confirmation
    else back notice: "Form saved."
    end
  end

  # What the form would look like with what is typed now. Saves nothing.
  # POST /account/signup_forms/:id/preview
  def preview
    @signup_form.assign_attributes(form_params)
    @signup_form.valid? # fills in the words that were left empty
    render json: {**Signups::Preview.new(@signup_form).to_h, checklist: render_to_string(partial: "account/signup_forms/checklist", formats: [:html], locals: {signup_form: @signup_form})}
  end

  # Who is on the list through this form, with what they agreed to.
  # POST /account/signup_forms/:id/download
  def download
    authorize! :download, @team.subscribers.new
    download = Signups::Download.new(@signup_form)
    file = download.to_file
    logger.info("[signups download] user=#{current_user.id} team=#{@team.id} form=#{@signup_form.id} rows=#{download.rows}")
    send_csv(file, "#{@signup_form.slug}-#{Date.current.iso8601}")
  end

  # DELETE /account/signup_forms/:id
  def destroy
    return back(alert: "People have signed up with this form, and it holds what they agreed to. Close it instead.") unless @signup_form.deletable?

    @signup_form.destroy!
    redirect_to account_team_signup_forms_path(@team), notice: "Form deleted.", status: :see_other
  end

  private

  # Through the user's own teams, so another team's form is a 404.
  def load_team_and_form
    if params[:id].present?
      @signup_form = SignupForm.where(team: current_user.teams).find(params[:id])
      @team = @signup_form.team
    else
      @team = current_user.teams.find(params[:team_id])
    end
  end

  def back(**flash) = redirect_to(edit_account_signup_form_path(@signup_form), status: :see_other, **flash)

  def publish
    @signup_form.publish!
    back notice: "Your form is on the web."
  rescue ActiveRecord::RecordInvalid
    back alert: "Saved, but not published. #{@signup_form.publish_problems.join(" ")}"
  end

  def close
    @signup_form.close!
    back notice: "Your form is closed."
  end

  # The page asks first. No tool can do this, and no other setting changes it.
  def set_confirmation
    @signup_form.confirm!(params[:then] == "confirmation_on")
    back notice: @signup_form.confirmation_required? ? "The confirmation email is on." : "The confirmation email is off. New people are added right away."
  rescue ActiveRecord::RecordInvalid
    back alert: "Saved, but nothing else changed. #{@signup_form.errors.full_messages.first}"
  end

  def send_test
    result = Signups::ConfirmationSender.new(@signup_form).test(current_user)
    if result.outcome == :sent
      back notice: "Saved. We sent the confirmation email to #{current_user.email}."
    else
      back alert: "Saved, but the test email didn't go out. #{result.error}"
    end
  end

  # Whether people have to confirm isn't here: that has buttons of its own.
  def form_params
    permitted = params.require(:signup_form).permit(
      :name, :public_name, :headline, :intro, :ask_first_name, :first_name_required, :button_label, :consent_line, :sender_address_id, :sequence_id,
      :confirmation_subject, :confirmation_message, :confirmation_button, :thanks_heading, :thanks_message, :redirect_url,
      tags: [], extra_fields: %i[key label kind required choices]
    )
    # The preview and a page sent back show these before validation could say no.
    @team.sender_addresses.find_by!(id: permitted[:sender_address_id]) if permitted[:sender_address_id].present?
    @team.sequences.find_by!(id: permitted[:sequence_id]) if permitted[:sequence_id].present?
    permitted[:redirect_url] = nil if params[:after] == "message"
    # A list with nothing left in it isn't sent at all.
    permitted[:tags] ||= []
    permitted[:extra_fields] = questions(permitted[:extra_fields])
    permitted
  end

  # In the order they are on the page. A new question gets its key from its
  # label. It keeps it when the label changes, so what people already answered
  # stays under one name.
  def questions(sent)
    rows = (sent.respond_to?(:values) ? sent.values : Array(sent)).map do |row|
      {"key" => row[:key].to_s, "label" => row[:label].to_s.squish, "kind" => row[:kind].to_s, "required" => row[:required] == "1",
       "choices" => row[:choices].to_s.lines.map(&:squish).reject(&:empty?)}
    end
    # One that was added and left empty.
    rows.reject! { it["label"].empty? && it["choices"].empty? }
    taken = rows.pluck("key")
    rows.each do |row|
      next if row["key"].present?
      base = row["label"].parameterize(separator: "_").sub(/\A[^a-z]+/, "").first(36).delete_suffix("_").presence || "question"
      row["key"] = [base, *(2..).lazy.map { "#{base}_#{it}" }.first(rows.size)].find { taken.exclude?(it) }
      taken << row["key"]
    end
  end
end
