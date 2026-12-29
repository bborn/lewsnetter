# This controller has been generated to enable Rails' resource routes.
# More information on https://docs.avohq.io/2.0/controllers.html
class Avo::TeamsController < Avo::ResourcesController
  private

  # Same as the settings page: a team with Stripe billing is deleted in a job.
  # How it went is on the team's page.
  def destroy_record_action
    @deleting_later = @record.delete_later?
    @deleting_later ? @record.delete_later : super
  end

  def destroy_success_message
    @deleting_later ? t("account.teams.deletion.in_progress") : super
  end
end
