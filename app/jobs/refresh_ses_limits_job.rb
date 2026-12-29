# Reads an AWS account's sending limits again, for teams that only send
# sequences. A campaign reads them itself when it starts.
class RefreshSesLimitsJob < ApplicationJob
  queue_as :default

  def perform(team)
    Ses::Pace.refresh(team)
  end
end
