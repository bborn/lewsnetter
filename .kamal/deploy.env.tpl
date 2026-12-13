# 1Password references only (no values). Committed on purpose.
# Use: secrets-run .kamal/deploy.env.tpl -- bundle exec kamal deploy
# .kamal/secrets reads these as $VARS; the registry password and master key it gets itself.
LITESTREAM_REPLICA_ACCESS_KEY_ID=op://Automation/Lewsnetter Litestream R2 Access Key ID/credential
LITESTREAM_REPLICA_SECRET_ACCESS_KEY=op://Automation/Lewsnetter Litestream R2 Secret Access Key/credential
SENTRY_DSN=op://Automation/Lewsnetter Sentry DSN/credential
STRIPE_WEBHOOKS_ENDPOINT_SECRET=op://Automation/Stripe Lewsnetter Webhook Secret/credential
ORIGIN_KEY=op://Automation/Lewsnetter Origin Private Key/credential
