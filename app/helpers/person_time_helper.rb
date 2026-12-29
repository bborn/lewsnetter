module PersonTimeHelper
  def person_time
    @person_time ||= PersonTime.new(user: current_user, team: @team || current_team)
  end

  # Which time zone a page's scheduled time is in, and where to choose one.
  def person_time_zone_note
    set = link_to("Set your time zone", main_app.edit_account_user_path(current_user), class: "underline")
    case person_time.source
    when :person then "Times are in #{person_time.zone.name}, your time zone."
    when :team then safe_join(["Times are in #{person_time.zone.name}, your team's time zone. ", set, "."])
    else safe_join(["Times are in UTC. ", set, "."])
    end
  end
end
