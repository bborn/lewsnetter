# Stops the boot when ALLOWED_HOSTS can't work, and turns every other host away
# when it is set. See lib/allowed_hosts.rb.
AllowedHosts.validate!
AllowedHosts.protect(Rails.application.config) if AllowedHosts.on?
Rails.application.config.to_prepare { ActiveStorage::DiskController.prepend(AllowedHosts::OnlyOwnImages) }
