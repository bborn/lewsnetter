# This controller has been generated to enable Rails' resource routes.
# More information on https://docs.avohq.io/3.0/controllers.html
class Avo::SubscribersController < Avo::ResourcesController
  def save_record_action = @record.update_by_hand || raise(ActiveRecord::RecordInvalid.new(@record))
end
