# Endpoint URLs are checked against the blocked hostnames and address ranges in
# config.outgoing_webhooks (loopback, private ranges, the cloud metadata
# address). The gem only applies that check to the Endpoint model when this is
# on, and it reads the setting when the model loads, so it is set here, before
# the app's models load.
BulletTrain::OutgoingWebhooks.advanced_hostname_security = true
