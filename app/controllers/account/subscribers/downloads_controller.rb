# "Download CSV" on the subscribers page, and on a segment's page for the
# people in it now. For admins only: everyone on a team may look at
# subscribers, but this takes all of them out at once.
class Account::Subscribers::DownloadsController < Account::ApplicationController
  # POST /account/teams/:team_id/subscribers/download
  def create
    @team = current_user.teams.find(params[:team_id])
    # Only a role that may `manage` subscribers has this.
    authorize! :download, @team.subscribers.new
    segment = @team.segments.find(params[:segment_id]) if params[:segment_id].present?
    people = segment ? segment.applies_to(@team.subscribers) : @team.subscribers

    download = Subscribers::Download.new(@team, people)
    # Finished before the first byte goes out, so an error can't leave someone
    # with half a file that looks complete.
    file = download.to_file
    logger.info("[subscribers download] user=#{current_user.id} team=#{@team.id} segment=#{segment&.id || "none"} rows=#{download.rows}")
    send_csv(file, [segment&.name&.parameterize.presence || "subscribers", Date.current.iso8601].join("-"))
  rescue Subscribers::Download::Busy
    redirect_back_or_to [:account, @team, :subscribers], alert: "This team already has a download going on. Try again in a minute."
  rescue Segment::InvalidPredicate, ActiveRecord::StatementInvalid => e
    raise unless segment
    logger.warn("[subscribers download] segment=#{segment.id} #{e.class}")
    redirect_to [:account, segment], alert: "Couldn't find the people in this segment. Edit the segment to fix it."
  end

  private

  def send_csv(file, name)
    response.headers["Cache-Control"] = "no-store"
    response.headers["Content-Length"] = file.size.to_s
    response.headers["Content-Disposition"] = ActionDispatch::Http::ContentDisposition.format(disposition: "attachment", filename: "#{name}.csv")
    self.content_type = "text/csv; charset=utf-8"
    self.response_body = Parts.new(file)
  end

  # Closing the file also deletes it.
  Parts = Data.define(:file) do
    def each
      while (part = file.read(64.kilobytes))
        yield part
      end
    ensure
      file.close
    end
  end
end
