require "csv"

class Account::Campaigns::DeliveriesController < Account::ApplicationController
  # Authorise read access on the parent campaign — Delivery itself isn't a
  # CanCan-managed resource, but read access on the campaign is the right
  # gate: anyone who can see a campaign can see its recipient list. This
  # mirrors how the postmortem controller scopes through the campaign.
  account_load_and_authorize_resource :campaign,
    through: :team,
    through_association: :campaigns

  # The tabs. "all" is the implicit default. Opened and clicked count people,
  # like the numbers above the list, and software has tabs of its own.
  STATUS_FILTERS = {
    "all" => :all,
    "opened" => :opened_by_person,
    "clicked" => :clicked_by_person,
    "bounced" => :bounced,
    "complained" => :complained,
    "unsubscribed" => :unsubscribed,
    "opened_by_software" => :opened_by_software,
    "clicked_by_software" => :clicked_by_software
  }.freeze
  DEFAULT_PER_PAGE = 50
  CSV_COLUMNS = %w[
    subscriber_email
    subscriber_name
    subscriber_external_id
    status
    sent_at
    delivered_at
    opened_at
    clicked_at
    bounced_at
    bounce_type
    bounce_subtype
    complained_at
    unsubscribed_at
    click_count
    last_clicked_url
    opened_by_software_at
    clicked_by_software_at
  ].freeze

  # SQLite's scalar MAX returns NULL for any NULL argument. Fall back to
  # creation only for rows without an event, such as skips and suppressions.
  LATEST_ACTIVITY = Arel.sql(<<~SQL.squish)
    COALESCE(NULLIF(MAX(
      COALESCE(deliveries.sent_at, ''),
      COALESCE(deliveries.delivered_at, ''),
      COALESCE(#{Delivery::PERSON_OPENED_AT}, ''),
      COALESCE(#{Delivery::PERSON_CLICKED_AT}, ''),
      COALESCE(deliveries.bounced_at, ''),
      COALESCE(deliveries.complained_at, ''),
      COALESCE(deliveries.unsubscribed_at, '')
    ), ''), deliveries.created_at)
  SQL
  private_constant :LATEST_ACTIVITY

  # GET  /account/campaigns/:campaign_id/deliveries
  # GET  /account/campaigns/:campaign_id/deliveries.csv
  #
  # HTML: paginated table of Deliveries for this campaign, with a status
  # tab filter. The tab strip submits as `?status=opened` etc. Sort is
  # most-recent-engagement-first so the freshest action is on top.
  #
  # CSV: streams *all* deliveries for this campaign (no pagination, no
  # status filter). Uses `find_each` + row-by-row CSV writes — fine up to
  # ~100k recipients; past that, switch to an async export job.
  def index
    @status = STATUS_FILTERS.key?(params[:status]) ? params[:status] : "all"

    respond_to do |format|
      format.html do
        scope = @campaign.deliveries.public_send(STATUS_FILTERS[@status])
          .with_engagement
          .includes(:subscriber)
          .order(LATEST_ACTIVITY.desc, id: :desc)

        @pagy, @deliveries = pagy(scope, count: scope.unscope(:select, :order).count, limit: DEFAULT_PER_PAGE, page_param: :page)
        @status_counts = status_counts
      end

      format.csv do
        filename = "campaign-#{@campaign.id}-deliveries-#{Time.current.strftime("%Y%m%d-%H%M%S")}.csv"
        response.headers["Content-Type"] = "text/csv; charset=utf-8"
        response.headers["Content-Disposition"] = ActionDispatch::Http::ContentDisposition.format(disposition: "attachment", filename: filename)
        response.headers["X-Accel-Buffering"] = "no" # nginx hint: don't buffer
        response.headers["Cache-Control"] = "no-cache"
        # Hand the response writer to CSV row-by-row. Rails wraps the
        # response body in an Enumerable when streaming, but for this
        # data volume a synchronous write to `response.stream` blows up
        # on default Rack — use a String IO and stream via a Live-style
        # enumerator instead. Simpler + correct for <100k rows: build
        # the whole CSV in memory and send. We document the limit above.
        send_data build_csv, filename: filename, type: "text/csv; charset=utf-8", disposition: "attachment"
      end
    end
  end

  private

  # One query per tab: the tabs overlap, so a single GROUP BY can't do it.
  def status_counts = STATUS_FILTERS.transform_values { |scope| @campaign.deliveries.public_send(scope).count }

  # Opens and clicks are people's. The last two columns are for when software
  # did and no person is known to have.
  def build_csv
    CSV.generate do |csv|
      csv << CSV_COLUMNS
      @campaign.deliveries
        .with_engagement
        .includes(:subscriber)
        .order(:id)
        .find_each(batch_size: 500) do |d|
          s = d.subscriber
          csv << [
            text_cell(s&.email),
            text_cell(s&.name),
            s&.external_id,
            d.status,
            d.sent_at&.iso8601,
            d.delivered_at&.iso8601,
            d.person_opened_at&.iso8601,
            d.person_clicked_at&.iso8601,
            d.bounced_at&.iso8601,
            d.bounce_type,
            d.bounce_subtype,
            d.complained_at&.iso8601,
            d.unsubscribed_at&.iso8601,
            d.person_clicks,
            text_cell(d.person_last_url),
            d.only_software_opened_at&.iso8601,
            d.only_software_clicked_at&.iso8601
          ]
        end
    end
  end

  # Strangers choose their own name and address on a sign-up form, and a spreadsheet runs
  # a cell that starts like a formula. The ' makes it text.
  def text_cell(text) = text&.match?(/\A[=+\-@\t\r]/) ? "'#{text}" : text
end
