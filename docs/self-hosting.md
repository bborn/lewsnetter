# Self-hosting Lewsnetter

The hosted version at app.lewsnetter.dev costs $9/month per team and just works. Self-hosting costs at least that in time + ops — you're trading dollars for control.

**Choose self-host if:**
- You want full code control (security audit, custom features, integrate with internal systems)
- You have strong opinions about infra (a server you already run, specific region, your own backup strategy)
- You're philosophically committed to running your own software
- You're a Rails shop and modifying the source is your superpower

**Use the hosted version if:**
- You just want it to work
- $9/month is less than your time

OK, you're self-hosting. Here's the walkthrough.

## Architecture

```
            ┌─────────────────────────┐
            │  Cloudflare (proxy)     │  Orange-cloud + Full (Strict) SSL
            └────────────┬────────────┘
                         │ TLS via Origin CA cert
            ┌────────────▼────────────┐
            │  kamal-proxy (Hetzner)  │  TLS terminator + routing
            │  Hostnames:             │
            │   - app.example.com     │
            │   - email.tenant.com    │
            └────────────┬────────────┘
                         │
            ┌────────────▼────────────┐
            │  Rails 8 (Puma :3000)   │  Web role
            │  Solid Queue worker     │  Background jobs
            │  Litestream replicator  │  → R2 backup every few sec
            └────────────┬────────────┘
                         │
            ┌────────────▼────────────┐
            │  SQLite on local disk   │  /rails/storage (named volume)
            └─────────────────────────┘
```

Two container roles off one image: `web` and `worker`. SQLite on a Docker named volume.

**Cloudflare R2 is optional.** Out of the box (no R2 setup), SQLite databases and Active Storage uploads live entirely on the persistent `lewsnetter_storage` volume and survive redeploys — zero Cloudflare account required. If you opt in, Litestream streams the DB files to Cloudflare R2 (or any S3-compatible target) so you can recover from a total server loss. Opt in by setting `LITESTREAM_REPLICA_BUCKET` (+ credentials) — see the two paths in Step 4. Uploads are a separate switch: they move to R2 only when you give them their own keys (`UPLOADS_*`), and until then they stay on the volume, outside the Litestream backup.

> The R2 backup path in the diagram above (the Litestream → R2 arrow) only exists when you enable it. The volume-only default stops at the SQLite-on-disk box.

## Prerequisites

| | What | Notes |
|---|---|---|
| **Server** | Hetzner CPX21 (~$8/mo) | 1-CPU/2GB is fine for low-traffic. Bump up for heavy lists. |
| **Domain** | Anything you control | You'll point it at the server's IP. |
| **Cloudflare** | Free account | Used as proxy + Origin CA cert authority. |
| **GHCR or Docker registry** | GitHub Container Registry works | Kamal pushes images here. |
| **Backup target** | _Optional_ — Cloudflare R2 or any S3-compatible bucket | Off-box DB backup via Litestream. Skip it and your data lives on the volume only (fine for low-stakes deploys; back the volume up yourself). |
| **AWS** | An SES account | The product needs this to send. |

## Step 1: Provision the server + DNS

```sh
# Hetzner Cloud → create a CPX21 in your region
# SSH in once, set up a non-root user (kamal will work as root over SSH)
```

Point your domain (or subdomain) at the server's IP via your DNS provider. If you're using Cloudflare DNS, set the proxy to "orange cloud" (proxied) for TLS termination.

## Step 2: Cloudflare zone + Origin CA cert

1. Add your domain to Cloudflare. Update nameservers at your registrar.
2. SSL/TLS → **Full (Strict)**.
3. SSL/TLS → Origin Server → **Create Certificate** for `*.example.com, example.com`. Save the cert + key — you'll paste them into `.kamal/secrets` in step 4.

## Step 3: Fork + clone

```sh
git clone https://github.com/bborn/lewsnetter.git
cd lewsnetter
```

Or fork on GitHub and clone your fork — you'll probably want to commit your own marketing copy / branding.

### Encryption keys

Subscriber and suppression emails and each team's AWS keys are encrypted in the database with Active Record encryption. The development keys in this repository are public, so production needs its own, and the app refuses to boot in production without them.

Generate a set:

```sh
bin/rails db:encryption:init
```

Then store it one of two ways:

- **Credentials (recommended).** `config/credentials.yml.enc` in the repository is encrypted with the upstream master key, so delete it first, then run `bin/rails credentials:edit`. That creates your own `config/master.key`, which Step 4 passes to the app. Paste the generated block in as is:

  ```yaml
  active_record_encryption:
    primary_key: ...
    deterministic_key: ...
    key_derivation_salt: ...
  ```

- **Env vars.** Set `AR_ENCRYPTION_PRIMARY_KEY`, `AR_ENCRYPTION_DETERMINISTIC_KEY` and `AR_ENCRYPTION_KEY_DERIVATION_SALT` in `.kamal/secrets` and list all three under `env.secret` in `config/deploy.yml`.

Keep a copy somewhere safe, such as a password manager. If you lose the keys, the encrypted columns can't be decrypted again, backups included.

## Step 4: Create `.kamal/secrets`

The file format + every required variable is documented in [`config/deploy.yml`](../config/deploy.yml). There are two paths — pick one.

The `config/credentials.yml.enc` in this repo belongs to the hosted app and only its key opens it. You don't need that key. Follow [Running without the credentials file](#running-without-the-credentials-file) along with the path you pick, or replace the file with your own (delete it, then run `bin/rails credentials:edit`).

### Path A — Minimal (no R2, volume-only) — the default

No Cloudflare R2 account needed. SQLite + uploads live on the persistent volume. Note the two `LITESTREAM_REPLICA_*` lines are still present but **left empty** — Kamal errors on a secret that's *missing* from this file, but an empty value is fine and keeps litestream dormant.

```sh
cat > .kamal/secrets <<'EOF'
KAMAL_REGISTRY_PASSWORD=$(gh auth token)
# Only if you made your own credentials file. Otherwise leave it empty.
RAILS_MASTER_KEY=$(cat config/master.key)

# Cloudflare R2 backup is OFF — leave these empty (don't delete the lines).
LITESTREAM_REPLICA_ACCESS_KEY_ID=
LITESTREAM_REPLICA_SECRET_ACCESS_KEY=

# Leave these values empty unless you enable billing or Sentry.
STRIPE_PUBLISHABLE_KEY=
STRIPE_SECRET_KEY=
STRIPE_WEBHOOKS_ENDPOINT_SECRET=
SENTRY_DSN=

# Your own account email gets instance admin access (/admin/avo) once
# the address is verified.
DEVELOPER_EMAILS=you@example.com
# Optional: verified operator emails whose teams connect SES without a
# subscription. "@yourdomain.com" covers every verified address there.
BILLING_EXEMPT_EMAILS=

ORIGIN_CERT='-----BEGIN CERTIFICATE-----
... (Cloudflare Origin CA cert, multi-line, in quotes)
-----END CERTIFICATE-----'

ORIGIN_KEY='-----BEGIN PRIVATE KEY-----
... (Cloudflare Origin CA key, multi-line, in quotes)
-----END PRIVATE KEY-----'
EOF
chmod 600 .kamal/secrets
```

Then in Step 5, **delete the `env.clear.LITESTREAM_REPLICA_*` block** from `config/deploy.yml`. With `LITESTREAM_REPLICA_BUCKET` unset, the entrypoint skips litestream entirely and Active Storage uses the local volume.

### Path B — With R2 backup (optional)

Same as Path A, but fill in real R2 credentials and keep the `LITESTREAM_REPLICA_*` block in `config/deploy.yml`:

```sh
LITESTREAM_REPLICA_ACCESS_KEY_ID=<r2-access-key>
LITESTREAM_REPLICA_SECRET_ACCESS_KEY=<r2-secret-key>
```

You'll also need to point `config/deploy.yml`'s `env.clear.LITESTREAM_REPLICA_BUCKET` / `_ENDPOINT` / `_REGION` at your own bucket.

This backs up the databases only. To keep uploaded files in R2 as well, set the five `UPLOADS_*` settings below, or add `cloudflare.r2_uploads` to your own encrypted credentials with `access_key_id`, `secret_access_key`, `bucket` and an `https://` `endpoint` (`email_media_bucket` is optional, `lewsnetter-email-media` if you leave it out). Without either, uploads stay on the volume and you need to back them up yourself.

**Running more than one copy of the app?** Two copies that write to the same place in the same bucket overwrite each other's backups. Give each copy its own bucket, with a key that can only reach that bucket. If they have to share one, set `env.clear.LITESTREAM_REPLICA_PREFIX` to a different folder name for each copy (for example `staging`). Leave it unset on a copy that already has backups: after a change, the app looks for its backups in the new folder and the old ones stay where they were.

### Running without the credentials file

Every secret can come from an environment setting instead of `config/credentials.yml.enc`. Leave `RAILS_MASTER_KEY=` empty in `.kamal/secrets` and set these.

**Secrets go in `.kamal/secrets`, and their names go under `env.secret` in `config/deploy.yml`. Never put a secret under `env.clear`:** that part of the file is committed to git.

| Setting | Where | What it is |
|---|---|---|
| `SECRET_KEY_BASE` | secret | **Required.** Signs sessions. Make one with `openssl rand -hex 64` |
| `AR_ENCRYPTION_PRIMARY_KEY` | secret | **Required.** `primary_key` from `bin/rails db:encryption:init`, which makes all three [encryption keys](#encryption-keys) |
| `AR_ENCRYPTION_DETERMINISTIC_KEY` | secret | **Required.** `deterministic_key` from that command |
| `AR_ENCRYPTION_KEY_DERIVATION_SALT` | secret | **Required.** `key_derivation_salt` from that command |
| `SYSTEM_MAIL_ACCESS_KEY_ID` | secret | Amazon SES key for the app's own email: password resets, invitations, address checks |
| `SYSTEM_MAIL_SECRET_ACCESS_KEY` | secret | The secret for that key |
| `SYSTEM_MAIL_REGION` | clear | SES region. Optional, `us-east-1` if you leave it out |
| `SUPPORT_EMAIL` | clear | From address of that email. It must be verified in that SES account |
| `UPLOADS_ACCESS_KEY_ID` | secret | Cloudflare R2 key for uploaded files. It has to reach both buckets below |
| `UPLOADS_SECRET_ACCESS_KEY` | secret | The secret for that key |
| `UPLOADS_ENDPOINT` | clear | `https://<account id>.r2.cloudflarestorage.com`, without a bucket name at the end |
| `UPLOADS_BUCKET` | clear | Bucket for uploaded files |
| `UPLOADS_EMAIL_MEDIA_BUCKET` | clear | Bucket for images in emails. Keep both buckets private |
| `TURNSTILE_SITE_KEY`, `TURNSTILE_SECRET_KEY` | secret | Optional, but set both before you turn off the confirmation email of a sign-up form. See [below](#sign-up-forms-without-a-confirmation-email) |
| `ANTHROPIC_API_KEY` | secret | Optional. Turns on the AI features |
| `CF_AIG_TOKEN` | secret | Optional. Cloudflare AI Gateway token |
| `LLM_PROVIDER`, `LLM_BASE_URL`, `LLM_DEFAULT_MODEL` | clear | Optional. Which AI provider, URL and model to use |
| `AI_MAX_STEPS` | clear | Optional. Tool calls the agent may make for one message before it stops and asks to carry on. `40` if you leave it out |
| `AI_MONTHLY_LIMIT_PER_TEAM`, `AI_MONTHLY_LIMIT_ALL_TEAMS`, `AI_LIMIT_NOTES_TO` | clear | Optional. See [Limiting the AI](#limiting-the-ai-optional). Without them there is no limit |

Good to know:

- **System email and uploads are each all or nothing.** Leave a whole group out and the app runs without it: uploads stay on the volume. Set part of a group and the app refuses to start and names what is missing. The same goes for a half-filled group in the credentials file. For system email the group is the key, the secret and `SUPPORT_EMAIL`. `SUPPORT_EMAIL` on its own is fine.
- **Settings win over the credentials file.** Once one setting in a group is there, nothing in that group comes from the file.
- **Turn on uploads to R2 before people upload files, or copy the files first.** The app doesn't move them, and images in emails you already sent stop loading if their files aren't in the new bucket.
- **Don't remove the `UPLOADS_*` settings later** unless you copy the files back first. Files already uploaded stay in the bucket, but the app can't reach them any more.
- **If you had backups on and no upload keys before this version**, uploads that failed then may still be listed under the storage name `amazon`. Opening or deleting one now raises a `KeyError`; the files were never stored.

For example, add this to `.kamal/secrets`:

```sh
RAILS_MASTER_KEY=
SECRET_KEY_BASE=<openssl rand -hex 64>
AR_ENCRYPTION_PRIMARY_KEY=<primary_key>
AR_ENCRYPTION_DETERMINISTIC_KEY=<deterministic_key>
AR_ENCRYPTION_KEY_DERIVATION_SALT=<key_derivation_salt>
SYSTEM_MAIL_ACCESS_KEY_ID=<ses-access-key>
SYSTEM_MAIL_SECRET_ACCESS_KEY=<ses-secret-key>
UPLOADS_ACCESS_KEY_ID=<r2-access-key>
UPLOADS_SECRET_ACCESS_KEY=<r2-secret-key>
```

and this to `config/deploy.yml`, next to what is already there:

```yaml
env:
  clear:
    SYSTEM_MAIL_REGION: "us-east-1"
    SUPPORT_EMAIL: "help@example.com"
    UPLOADS_ENDPOINT: "https://<account id>.r2.cloudflarestorage.com"
    UPLOADS_BUCKET: "acme-post-uploads"
    UPLOADS_EMAIL_MEDIA_BUCKET: "acme-post-email-media"
  secret:
    - SECRET_KEY_BASE
    - AR_ENCRYPTION_PRIMARY_KEY
    - AR_ENCRYPTION_DETERMINISTIC_KEY
    - AR_ENCRYPTION_KEY_DERIVATION_SALT
    - SYSTEM_MAIL_ACCESS_KEY_ID
    - SYSTEM_MAIL_SECRET_ACCESS_KEY
    - UPLOADS_ACCESS_KEY_ID
    - UPLOADS_SECRET_ACCESS_KEY
```

Write real values in `.kamal/secrets`, not a command that makes a new one, or every deploy changes your keys. List a name under `env.secret` only if it has a line in `.kamal/secrets`, even an empty one: Kamal stops on a missing one.

### Sign-up forms without a confirmation email

A sign-up form asks people to confirm by email. Whoever manages a team can turn that off for a form. The app then uses [Cloudflare Turnstile](https://developers.cloudflare.com/turnstile/) to keep bots out:

1. In the Cloudflare dashboard, make a Turnstile widget in **invisible** mode. Its hostname is the one in your `BASE_URL`. Customers' link hosts don't have to be on it.
2. Put its two keys in `TURNSTILE_SITE_KEY` and `TURNSTILE_SECRET_KEY`. With only one of them, or with Cloudflare's published test keys, the app refuses to start in production.
3. Invisible mode asks you to point to Cloudflare's [Turnstile Privacy Addendum](https://www.cloudflare.com/turnstile-privacy-policy/) in your privacy policy. The app's own `/privacy` page does that once the keys are set.

> **Without the keys, nothing keeps bots out of such a form.** Anybody can write a script that puts hundreds of other people's addresses on your list every day, and your next campaign goes to all of them. Enough bounces and spam reports, and Amazon stops all email from your account, for every team on it. Leave the confirmation email on until you have the keys. If you take payments for the app (`STRIPE_SECRET_KEY`), it can't be turned off without them.

## Step 5: Edit `config/deploy.yml`

The shipped config is for the hosted Lewsnetter deployment. You'll want to change:
- `servers.web.hosts` and `servers.worker.hosts` → your server's IP
- `proxy.hosts` → your domain(s). Tenant-branded hosts can go in `KAMAL_EXTRA_PROXY_HOSTS` (comma-separated) or `.kamal/extra_proxy_hosts` (one per line) instead
- `env.clear.BASE_URL` → your app URL
- `env.clear.APP_BASE_URL` → leave unset for a single host; set it to the app URL only if you split marketing and app across hosts
- `env.clear.MARKETING_BASE_URL` → drop it unless you split marketing + app onto two hosts; single-host deployments leave it unset
- `env.clear.BRANDED_HOST_CNAME_TARGET` → drop it unless tenants brand their unsubscribe/tracking subdomains; if you keep it, point it at a DNS-only host that resolves straight to your origin. Unset, it falls back to the `BASE_URL` host
- `env.clear.LEWSNETTER_LEGAL_EMAIL` + `LEWSNETTER_ABUSE_EMAIL` → real mailboxes you check
- `env.clear.LEWSNETTER_LEGAL_ENTITY` → your company's legal name, used in the terms, privacy policy and DPA (and `LEWSNETTER_LEGAL_ADDRESS` to show its address). Replace or remove the value in the shipped `deploy.yml`
- `env.clear.LEWSNETTER_PUBLIC_SIGNUPS` → the shipped config has `"true"`; set it to `"false"` except for a controlled window if you need to create the first operator account
- `env.clear.MCP_ACCESS_TOKEN_MINUTES` (optional; the shipped config has `"43200"`, 30 days) → how long a connected AI app's access lasts before the app has to renew it, for example `"60"`. Unset, it never expires. Set it before anyone connects an app: apps that are already connected keep what they had, even if they renew or are approved again, until you revoke their tokens
- `env.clear.LITESTREAM_REPLICA_*` → **Path A (no R2):** delete this block. **Path B (R2):** point it at your R2 / S3 bucket details
- `registry.username` → your GHCR (or other) username

## Step 6: Deploy

```sh
bundle exec kamal setup    # first run only — installs Docker, builds + pushes image, starts containers
```

About 5-15 minutes later, your app is live at https://your-domain.com. Creating a team account does not grant instance admin access. Sign up with the address listed in `DEVELOPER_EMAILS`, then verify it. If you opened public signups to create it, set `LEWSNETTER_PUBLIC_SIGNUPS` back to `false` and redeploy.

### Verify your operator email

`DEVELOPER_EMAILS` and `BILLING_EXEMPT_EMAILS` only count an account whose email address is verified, so whoever signs up first with your address can't take over the instance. Every new account gets a verification link by email when it signs up and again whenever its email changes. Until then the account works normally, without operator access.

If outgoing mail is set up (`SYSTEM_MAIL_*` settings, or `system_mail` in your credentials), open the link in that email while signed in to that account. You can send a new one from your account settings.

On a fresh install, mail usually isn't set up yet. Verify your account from the server instead:

```sh
bundle exec kamal app exec --reuse 'bin/rails "users:verify_email[you@example.com]"'
```

After that, `/admin/avo` opens for that account.

Subsequent deploys:

```sh
bundle exec kamal deploy
```

## Step 7 (optional): CI deploys via GitHub Actions

There's a workflow at [`.github/workflows/deploy.yml`](../.github/workflows/deploy.yml). It expects these GitHub Actions secrets:
- `SSH_PRIVATE_KEY` — for connecting to your server
- `SERVER_HOST` — server IP
- `RAILS_MASTER_KEY` (leave unset if you run without the credentials file. The workflow only passes on the secrets it lists, so add each extra one from Step 4 to its `env:` and to the lines that write `.kamal/secrets`)
- `ORIGIN_CERT` + `ORIGIN_KEY`
- `LITESTREAM_REPLICA_ACCESS_KEY_ID` + `_SECRET_ACCESS_KEY` — **optional** (Path B only); leave unset for a volume-only deploy and the workflow writes empty values
- `STRIPE_PUBLISHABLE_KEY` + `_SECRET_KEY` + `_WEBHOOKS_ENDPOINT_SECRET` (only if you enable billing)
- `SENTRY_DSN` (optional; leave unset if you do not use Sentry)
- `DEVELOPER_EMAILS` — your account email, for instance admin access (the account's email has to be verified)
- `BILLING_EXEMPT_EMAILS` (optional; also requires a verified email)
- `KAMAL_EXTRA_PROXY_HOSTS` (optional; comma-separated tenant-branded hosts)

Add those, push to master, and CI redeploys on every commit.

## Limiting the AI (optional)

Set an AI key and everything AI works, with no limit. If other teams use your copy and you want to cap what they spend on your key, set any of these:

- `AI_MONTHLY_LIMIT_PER_TEAM`: dollars of AI each team may use a month, like `5` or `2.50`
- `AI_MONTHLY_LIMIT_ALL_TEAMS`: dollars for all teams together
- `AI_LIMIT_NOTES_TO`: an address that gets an email when a team, or all of them, used 80% and 100%

They can also go in the credentials file, under `llm`, as `monthly_limit_per_team`, `monthly_limit_all_teams` and `limit_notes_to`. To give one team its own amount, set "Ai monthly limit" on its page in the instance admin.

Where a limit applies, a team's admins also get an "AI" page in the account menu to save the team's own Anthropic key. That team's AI then runs on its own key, straight to Anthropic, past your gateway if you use one. It has no limit and isn't counted. If the key fails, the team is told so, and your key is never used instead. Without a limit there is no such page, and your key works for everyone as before. The keys are encrypted with your Active Record encryption keys, and nobody can read them back in the app.

Months are UTC. The amounts are what the calls cost at your provider's list price. A call whose price isn't known counts at the price of your default model, or 2 cents if that isn't known either. A request that is running when the amount runs out stops once the team is 10% over. An action somebody approves still runs then, but the agent doesn't go on after it.

Anyone who can sign up can create more teams, each with its own amount. If your copy has open sign-up, set the limit for all teams too.

### Selling more AI (optional)

With a limit, and Stripe set up as under [Billing](#billing-optional), teams can buy more AI from you in packs. Set all of these, or none. While they are empty, or without a limit or Stripe, nothing about buying shows anywhere.

- `AI_PACK_PRICE`: what a pack costs, like `5` or `7.50`
- `AI_PACK_CURRENCY`: the currency of that price, like `usd` (only ones with cents)
- `AI_PACK_AI`: dollars of AI in a pack, counted at your provider's list price like the limits. Leave room below the price for Stripe's fee.
- `AI_PACK_REFUND_DAYS`: how long you refund a pack nobody used, in days, or `0` for no refunds. The AI page and the terms say this number.
- `AI_PACK_MONTHLY_MAX`: optional, the most one team can spend on packs in a month. It keeps the damage small when somebody pays with a stolen card.

In the credentials file they are `pack_price`, `pack_currency`, `pack_ai`, `pack_refund_days` and `pack_monthly_max`, under `llm`.

In Stripe, add `charge.refunded`, `charge.refund.updated`, `charge.dispute.created`, `charge.dispute.updated` and `charge.dispute.closed` to your webhook endpoint. There is no product to create.

- An admin pays once on Stripe's page. No card is saved, and it doesn't start a subscription.
- The month's own AI is used first. Bought AI doesn't expire and doesn't count toward the limit for all teams.
- Refund a payment in the Stripe Dashboard, and the app takes back what is left of its AI. The app doesn't check whether the pack was used or how old it is. The team's page in the instance admin shows how much is left.
- When a payment is disputed, the AI for the disputed amount is taken back and the team can't buy until the bank has decided. If you win, what wasn't used comes back.
- An hourly job catches payments whose webhook got lost. It also asks about each paid pack once a day, for 120 days, in case a refund or dispute did.
- A payment for a team that was deleted meanwhile is refunded by itself.

Your terms (`/terms`) and privacy page mention packs while they are for sale. Read them before you start.

## Answer only on your own hosts (optional)

| Setting | What it does | Default |
|---|---|---|
| `ALLOWED_HOSTS` | Extra host names the app answers on, separated by commas, like `old.example.com,www.example.com`. Any other host gets a plain 404 | Unset: the app answers on any host |

Add it to `env.clear` in `config/deploy.yml`, next to `BASE_URL`, which it needs. The hosts of `BASE_URL`, `APP_BASE_URL` and `MARKETING_BASE_URL` are always allowed, so if you have no others, set `ALLOWED_HOSTS` to the host of `BASE_URL` to turn the check on. A team's own link host keeps working without being listed, but only for what the people it emails open: unsubscribe, tracking links and images. `/up` answers on any host, for health checks. The addresses given to AI clients and to Amazon then always come from `BASE_URL`, never from the request. List names only, without `https://`, a path, a port or `*`; the app refuses to start on anything else. If a proxy in front of the app replaces the `Host` header with a name of its own, list that name too.

A team's links also keep opening on every link host it has had since you installed this version, so changing the host doesn't break emails already sent. Keep the old host in DNS and in the proxy for as long as you want them to work. Those hosts set no cookie and run no script, and an image or a tracked click opens only on a host of the team that sent it. A team can't take one of the app's own hosts as its link host.

A link host belongs to one team. When a team types a new one, the Email Sending page shows a DNS record to add, `_link-host.<host>`. Once the app finds it, the team's links use the host; until then they stay as they were. The app asks the name servers that its own server uses. Hosts that teams had before this version count as shown. After a team is deleted, another team can have its host in the same way.

Whoever runs the install can also set a team's link host in the admin area, without the record. The app never gives a team's host to another team that exists. Do that by hand, and only after you have looked at the domain's DNS: delete the host's rows in the `link_hosts` table and set it for the new team. Links that the first team sent on that host then stop working.

### Links for customers without a domain

A team that has no link host of its own puts its unsubscribe, tracking and image links on the app's host. If you send for customers, one of them can then hurt your app's name with spam filters. Give those links a domain of their own, one you use for nothing else:

| Setting | What it does | Default |
|---|---|---|
| `CUSTOMER_DOMAIN` | A domain like `example.net`. Each team without a link host gets a name under it, like `acme-shop.example.net`. Needs `ALLOWED_HOSTS` | Unset: those links stay on the app's host |
| `CUSTOMER_DOMAIN_RESERVED` | Names no team gets, separated by commas, like `shop,news`. `www`, `mail`, `app`, `support` and others like them are always reserved | None |

The name comes from the team's name, the first time the team needs a link. It doesn't change when the team is renamed, and it never goes to another team, not even after the team is deleted. The domain can't be, contain or be part of a host the app answers on. Links in emails sent before you turned this on keep working on the app's host.

You need three things before you set it:

1. **DNS:** a wildcard record, `*.example.net`, that points where your app's own host points.
2. **A certificate for `*.example.net`.** Let's Encrypt gives one only through a DNS check, which Kamal's proxy doesn't do, so bring your own. With `proxy.ssl.certificate_pem` in `config/deploy.yml`, the one certificate has to cover both the app's hosts and `*.example.net`.
3. **The proxy:** add `"*.example.net"` to `proxy.hosts` in `config/deploy.yml`, with the quotes, or to `KAMAL_EXTRA_PROXY_HOSTS`. Kamal's proxy (tried with v0.10.5) takes one name in place of the `*`: `acme-shop.example.net` works, `a.b.example.net` and `example.net` don't.

The public pages of [sign-up forms](signup-forms.md), which every team has, are on the same hosts:

- **`ALLOWED_HOSTS` isn't set:** a team without a link host has its forms on the app's own host. That is fine when all teams are yours.
- **`ALLOWED_HOSTS` is set, `CUSTOMER_DOMAIN` isn't:** a team can make forms, but needs a link host of its own to publish one. Otherwise a customer's page would be on the host where people sign in.
- **Both are set:** every team can publish, under its name.

If you change `CUSTOMER_DOMAIN` later, teams get new names under the new domain. Links under the old one keep working while its DNS, certificate and proxy entry are there.

## Your own brand (optional)

These settings put your name, logo, colours and font on the signed-in app, the sign-in pages, system emails, error pages and the name AI clients see over MCP. Add them to `env.clear` in `config/deploy.yml`. Leave them all out and nothing changes.

| Setting | What it does | Default |
|---|---|---|
| `BRAND_NAME` | The name of the app | `LEWSNETTER_COMPANY` if set, else Lewsnetter |
| `BRAND_LOGO` | Logo in the menu bar, sign-in pages, emails and error pages | The name as text |
| `BRAND_LOGO_DARK` | Logo for dark mode | `BRAND_LOGO` |
| `BRAND_STYLESHEET` | Your colours and font. See [Colours and font](#colours-and-font) | The Lewsnetter colours |
| `BRAND_EMAIL_BUTTON_COLOR` | Buttons in system emails, like `#1D4ED8`. The label is white, or black if white would be hard to read (under 4.5:1) | `#C2410C` |
| `BRAND_EMAIL_LINK_COLOR` | Links in system emails, on white | `#C2410C` |
| `BRAND_ICON` | Browser tab icon. Use a square PNG or SVG | The Lewsnetter icon, or none once the app has another name |
| `SUPPORT_EMAIL` | From address of system emails, and the address they tell people to write to | `system_mail.from` in your credentials |
| `BRAND_SENDER_NAME` | Name beside that address | The name of the app; no name if that is still Lewsnetter |
| `BRAND_MCP_NAME` | Name AI clients see | The name of the app in lowercase with dashes |
| `BRAND_SESSION_COOKIE` | Name of the session cookie. Changing it signs everyone out once | `_lewsnetter_session` |
| `BRAND_SOURCE_LINKS` | `false` hides links to the source code in the footer and on the Sync setup page | `true` |
| `SOURCE_REPO_URL` | Where those links go | This repo |

**If you already set `LEWSNETTER_COMPANY`**, it now names the whole app, not only the legal pages. With just that set:

- the name shows on signed-in and sign-in pages, emails, error pages and the API docs, and the menu bar starts with it
- system emails are sent from that name, not only the bare address
- emails show the name as text at the top
- the browser tab shows no icon until you set `BRAND_ICON`
- AI clients see the name over MCP

Set `BRAND_NAME` to use a different name in the app. A `LEWSNETTER_COMPANY` over 60 characters, or with any of `< > { } " \`, still works on the legal pages, but the app keeps the name Lewsnetter.

A logo or icon is either an `https://` URL or an image file (SVG, PNG, JPG, GIF, WebP or ICO) you mount into the container's `public/` folder. To mount files, put them on the server and add the folder to `volumes` in `config/deploy.yml`:

```yaml
volumes:
  - "lewsnetter_storage:/rails/storage"
  - "/srv/brand:/rails/public/brand:ro"
env:
  clear:
    BRAND_NAME: "Acme Post"
    BRAND_LOGO: "/brand/logo.png"
    BRAND_ICON: "/brand/icon.png"
    BRAND_STYLESHEET: "/brand/theme.css"
    BRAND_EMAIL_BUTTON_COLOR: "#1D4ED8"
    BRAND_EMAIL_LINK_COLOR: "#1D4ED8"
```

The container runs as user 1000, so the files must be readable by everyone (`chmod 644`). The app refuses to start if a setting can't work, for example when the logo file is missing, and the error says which one. Use a PNG or JPG logo if you want it in emails: Gmail and Outlook don't show SVG, so emails use your name instead. They also do that if the logo file goes missing later. A mounted `BRAND_LOGO` other than an SVG is attached to every system email, so it can be at most 1 MB. A symbolic link has to point to a file inside `public/`.

The logo is shown 28px high in the menu bar and 40px high on sign-in, so crop empty space around it and use a transparent background.

### Colours and font

`BRAND_STYLESHEET` is the path of a CSS file in the same mounted folder. It loads after the app's own CSS and sets variables, once for light mode and once for dark. Anything you leave out keeps the Lewsnetter value, so set related ones together. A button colour without its hover goes orange when you point at it, and a new card colour may need a new muted text colour to stay readable.

```css
@import url("https://fonts.googleapis.com/css2?family=Nunito+Sans:wght@400;500;600;700&display=swap");

:root {
  --brand-font: "Nunito Sans", sans-serif;
  --brand-font-mono: "Nunito Sans", sans-serif;
  --brand-label-case: none;
  --brand-label-spacing: 0;
  --brand-label-size: 12px;
  --brand-label-weight: 500;

  --brand-button: #1D4ED8;
  --brand-button-hover: #1E40AF;
  --brand-button-label: #FFFFFF;
  --brand-link: #1D4ED8;
  --brand-menu-active: #1D4ED8;
  --brand-menu-active-wash: #EFF6FF;
  --brand-focus: #1D4ED8;
  --brand-accent-wash: #EFF6FF;
  --brand-accent-border: #BFDBFE;
  --brand-page: #F1F5F9;
  --brand-text: #0F172A;
  --brand-text-muted: #475569;
}

.dark {
  --brand-button: #93C5FD;
  --brand-button-hover: #BFDBFE;
  --brand-button-label: #0F172A;
  --brand-link: #93C5FD;
  --brand-menu-active: #93C5FD;
  --brand-menu-active-wash: rgb(147 197 253 / 0.12);
  --brand-focus: #93C5FD;
  --brand-accent-wash: rgb(147 197 253 / 0.12);
  --brand-accent-border: rgb(147 197 253 / 0.3);
  --brand-page: #0F172A;
  --brand-card: #1E293B;
  --brand-fill: #334155;
  --brand-border: #334155;
  --brand-field-border: #475569;
  --brand-text: #F1F5F9;
  --brand-text-muted: #CBD5E1;
}
```

| Variable | What it colours |
|---|---|
| `--brand-button`, `--brand-button-hover`, `--brand-button-label` | Main buttons, checkboxes, progress bars and other solid accents |
| `--brand-secondary`, `--brand-secondary-hover`, `--brand-secondary-label`, `--brand-secondary-border` | Secondary buttons |
| `--brand-link`, `--brand-link-hover` | Links and accent text. Hover follows the link colour if you leave it out |
| `--brand-menu`, `--brand-menu-active`, `--brand-menu-active-wash` | Menu items, the current one and its line, and the fill behind it in dropdowns |
| `--brand-focus` | The ring around the button, link or field in use |
| `--brand-accent-wash`, `--brand-accent-border` | Tinted cards, like "Finish setting up email sending", and the selected row in a list |
| `--brand-success`, `--brand-success-wash`, `--brand-success-border` | Text, fill and border of success messages and labels |
| `--brand-warning`, `--brand-warning-wash`, `--brand-warning-border` | The same for warnings |
| `--brand-error`, `--brand-error-wash`, `--brand-error-border` | The same for errors, and "Delete" labels. Solid red delete buttons stay red |
| `--brand-info`, `--brand-info-wash`, `--brand-info-border` | The same for notices |
| `--brand-page`, `--brand-card`, `--brand-fill` | The page, the cards on it, and small grey fills such as hovered rows |
| `--brand-border`, `--brand-field-border` | Lines and card edges, and the edges of form fields |
| `--brand-text`, `--brand-text-muted`, `--brand-label` | Text, quieter text, and table headings with other small labels |
| `--brand-font`, `--brand-font-mono` | Text, and labels, numbers and code. Set both to use one font everywhere |
| `--brand-label-case`, `--brand-label-spacing`, `--brand-label-size`, `--brand-label-weight` | Table headings and small labels. `none`, `0` and `12px` turn the spaced capitals into plain text. The weight is a number like `500` |

Any CSS colour works, including see-through ones. Check that text has a contrast of at least 4.5:1 with what is behind it, in both modes. The file is ordinary CSS, so you can add rules of your own, but only the variables are meant to keep working after an upgrade.

Campaigns your customers send never use these colours. Error pages, charts on the sequence pages and the Markdown editor keep their own.

Not covered yet: billing pages, and the public landing, pricing and facts pages. The legal pages read `LEWSNETTER_COMPANY`, so set that too.

### Fonts in emails

The fonts your customers choose for their emails come from your server, at `/fonts/` on the host of the links in the email. Nothing is loaded from Google, and there is nothing to set up. If you put something in front of the app that lets only some paths through, let `/fonts/` through too, and let it be cached: the files never change. Emails already sent keep loading them, so don't remove any. Gmail and Outlook don't show fonts like these and use a similar one.

## Billing (optional)

Leave the Stripe values empty and nobody is asked to pay. With `STRIPE_SECRET_KEY` set, a team needs a subscription to connect Amazon SES and to send, unless one of its members has a verified email listed in `BILLING_EXEMPT_EMAILS`.

To turn it on:

1. Set your price in the `pro` entry of `config/models/billing/products.yml`. The app sells one paid plan, the price that `pro.price` names. Keep both the `free` and `pro` entries.
2. Set `STRIPE_PUBLISHABLE_KEY` and `STRIPE_SECRET_KEY` in `.kamal/secrets`.
3. Run `bin/rails billing:stripe:populate_products_in_stripe` with your Stripe key, and put the price IDs it prints into `config/deploy.yml`, replacing the ones shipped there.
4. In Stripe, add a webhook endpoint at `https://your-domain.com/webhooks/incoming/stripe_webhooks` for `checkout.session.completed` and `customer.subscription.created`, `updated` and `deleted`. Put its signing secret in `STRIPE_WEBHOOKS_ENDPOINT_SECRET`. While that is empty, every webhook is answered with 400.
5. In the Stripe Dashboard, save your customer portal settings, so customers can manage and cancel their subscription.
6. Try it with test keys first. `stripe trigger checkout.session.completed` sends a test event: the endpoint should answer 200, and the web log should say it was skipped, because it isn't about a customer or price of yours. Live mode has its own keys, price IDs and signing secret, so repeat steps 2 to 5 with those.

Things to know when running it:

- Your Stripe account can have other products on it. A message that isn't about a customer, subscription, price or AI pack of this app is answered with 200 and not stored, and the log only has its type and id.
- With `RAILS_LOG_LEVEL=debug`, the log has each stored Stripe message in full once, with the customer's name and address.
- **Failed webhook jobs are not retried.** Check the event before re-running one by hand, within 30 days: after that only an event's id, type and date are kept. A `customer.subscription.created` or `updated` job asks Stripe for the current state first.
- A subscription event can arrive before its checkout has been linked, and that job fails. The checkout event copies the current state from Stripe, so you can leave it.
- **`UnknownPrice` errors** mean Stripe is billing a price the app doesn't know. Check that the price is in `products.yml` and that its `STRIPE_PRODUCT_..._PRICE_ID` variable is set.
- Keep retired prices in `products.yml`, with their variables set, for as long as anyone pays them. A running subscription on a missing price still follows Stripe, but a new one can't start, and events for one the app has no record of are ignored as another product's.
- Each subscription record follows one Stripe subscription. Once it has one, it can't be checked out again.

## Common gotchas

**SSL handshake failed (Cloudflare error 525).**
The Origin CA cert in `.kamal/secrets` doesn't match the hostname Cloudflare is sending. Confirm the cert SANs cover the hostname (`openssl x509 -in cert.pem -text | grep DNS`) and that kamal-proxy is using the right cert (`kamal app logs`).

**The agent doesn't answer, or says "This hasn't started yet".**
The agent's replies run in the worker (`bin/jobs`), in a process of their own, so a reply never holds up a page or a send. Without the worker nothing answers. Check that it is up: `kamal app details --roles worker`, and start it with `kamal app boot --roles worker`.

- **Memory.** The process takes about 100 MB when idle and up to 250 MB with twelve replies at once. On a server with 2 GB, watch it after you upgrade.
- **Limits.** Two replies at once for a person, four for a team, twelve for the whole app (`app/models/chat_reply.rb`). Whoever is over gets the message back to send again. If you raise the last one, raise the threads of the `replies` worker in `config/queue.yml` with it.
- **A deploy** hands running replies to the new worker, which goes on after the last finished step. The sentence being written is written again.
- **A worker that dies** (out of memory, for example) leaves the reply where it was for one to two minutes, until the check that runs every minute gives it to another. If something was being changed just then, the agent asks before it does the same again. A reply that is cut off three times stops and says so.

**"Background jobs are stuck or far behind" in the log, in Sentry or on the Email Sending page.**
The web process looks once a minute whether the jobs that run every minute have finished in the last five, and whether jobs are waiting that nobody takes. If not, scheduled campaigns and sequences don't go out. Check that the worker (`bin/jobs`) is up and restart it: `kamal app boot --roles worker`. It says so again when they run. `/up` stays green meanwhile, so the web pages stay up. The line in the log says which jobs are running: a large import can keep the worker busy for a while, and then it passes by itself. The first request after a start sets the looking going, and a deploy's own check of `/up` is enough. If the whole web process is down nothing is said, so let something outside the server watch `/up` too.

**Litestream isn't replicating.**
Check `kamal app logs | grep litestream`. Usually one of: R2 credentials wrong, bucket doesn't exist, or `litestream.yml` config path is wrong. The replica section in `litestream.yml` (repo root) should reference each SQLite file by absolute path.

**Database lost on container restart.**
Make sure `volumes:` in `config/deploy.yml` mounts `lewsnetter_storage:/rails/storage`. SQLite files live at `/rails/storage/lewsnetter_production*.sqlite3`.

**The marketing site and app are on the same host but I get a redirect loop.**
The hosted Lewsnetter splits `lewsnetter.dev` (marketing) and `app.lewsnetter.dev` (app). For a single-host deployment, set `BASE_URL` to your public HTTPS URL and leave both `APP_BASE_URL` and `MARKETING_BASE_URL` unset. The landing page and sign-in links stay on that host.

## Backups + restore

**Path A (no R2):** your data lives only on the `lewsnetter_storage` volume. It survives container restarts and redeploys, but NOT a server loss. Back it up yourself — e.g. a cron'd `sqlite3 .backup` of `/rails/storage/*.sqlite3` to off-box storage, or snapshot the Docker volume. If you outgrow this, switch to Path B.

**Path B (R2):** Litestream streams every SQLite write to R2 within seconds. To restore:

```sh
litestream restore -config /etc/litestream.yml /rails/storage/lewsnetter_production.sqlite3
```

If you set `LITESTREAM_REPLICA_PREFIX`, put it in front of that command with a slash at the end, which the app otherwise adds for you at boot:

```sh
LITESTREAM_REPLICA_PREFIX=staging/ litestream restore -config /etc/litestream.yml /rails/storage/lewsnetter_production.sqlite3
```

Test this BEFORE you need it. Spin up a second server, restore from R2, verify the restored DB opens cleanly.

## Updates

```sh
git pull
bundle exec kamal deploy
```

Migrations run automatically as part of the deploy. Roll back with `kamal rollback` if something goes wrong; SQLite + Litestream means you can also restore to a point-in-time if you really need to.

### If you upgraded on December 29 or 30, 2026

Two migrations from December 29 changed rows they should have left alone:

- Link hosts and uploaded pictures lost their team. With `ALLOWED_HOSTS` set, links in emails that use a team's own link host answered 404.
- Entries of sign-up forms were deleted, with the record of what people agreed to.

Subscribers, campaigns and sequences weren't touched.

**Are you affected?** Only if you deployed a commit from `b9e87026` (December 29) up to, but not including, `3b5a04fb` (December 30). Coming from an older version, upgrade straight to the newest one: it runs the same migrations safely. Sign-ups can only be missing if you also ran a version from December 29 before that, because forms were new that day.

**What the upgrade repairs.** Deploy the newest version. It gives link hosts and pictures their team back and logs a line like `2 link hosts and 14 images have their team again`. It leaves two things alone, because nothing says for certain whose they were:

- A picture that no email, template, sequence or brand kit uses, or that several teams use. It still opens in emails you sent. It's only missing from the team's pictures in the editor.
- With `CUSTOMER_DOMAIN`, a name the app gave to a team.

For the rest, open a console with `bundle exec kamal app exec -i --reuse "bin/rails console"`.

**Names under `CUSTOMER_DOMAIN`.** List the names without a team:

```ruby
LinkHost.where(team_id: nil).where.not(customer_domain: nil).pluck(:host)
```

A deleted team's name is in there too, and should stay that way. If you know whose a name is, this makes the links in that team's sent emails work again. New emails may use a new name.

```ruby
LinkHost.find_by!(host: "acme.example.net", team_id: nil).update!(team: Team.find_by!(name: "Acme"), customer_domain: nil)
```

**Are sign-ups missing?**

```ruby
ActiveRecord::Base.connection.select_value("SELECT seq FROM sqlite_sequence WHERE name = 'signups'")
Signup.minimum(:id)
```

If the first answers `nil`, there never was a sign-up. If the second answers `1`, none are missing. Otherwise the ones before that number are gone. That can also be because you deleted a form or a team, or because a sign-up nobody confirmed was cleaned up after 30 days.

**Getting them back** takes a backup from before the upgrade. Litestream keeps 7 days, so do this soon. Restore it next to the live database, never over it, with a time shortly before your upgrade:

```sh
bundle exec kamal app exec -r web --reuse "litestream restore -config /etc/litestream.yml -timestamp 2026-12-29T20:00:00Z -o /rails/storage/before-upgrade.sqlite3 /rails/storage/lewsnetter_production.sqlite3"
```

If you set `LITESTREAM_REPLICA_PREFIX`, put it in front as described under [Backups + restore](#backups--restore). With a backup of your own, copy the file to that place. Back up the live database too, then paste this in the console. It adds what is missing and changes nothing else. Nobody gets an email because of it.

```ruby
db = ActiveRecord::Base.connection
db.execute("ATTACH '/rails/storage/before-upgrade.sqlite3' AS old")
columns = (db.select_values("SELECT name FROM pragma_table_info('signups', 'old')") & Signup.column_names - ["next_try_at"]).join(", ")
db.update(<<~SQL)
  INSERT INTO signups (#{columns}) SELECT #{columns} FROM old.signups
  WHERE state <> 'received' AND id NOT IN (SELECT id FROM signups)
  AND team_id IN (SELECT id FROM teams) AND signup_form_id IN (SELECT id FROM signup_forms)
  AND (subscriber_id IS NULL OR subscriber_id IN (SELECT id FROM subscribers))
SQL
db.execute("DETACH old")
```

The number after the `INSERT` is how many came back. A sign-up you deleted on purpose since the backup comes back too, so delete that one again. Then delete `before-upgrade.sqlite3`: it holds everybody's data.

### Rotating off the public encryption keys

Installs set up before the encryption key check may have run on the public development keys. If yours did, the app still boots, and on every boot it logs an error (sent to Sentry too, if you set `SENTRY_DSN`) that starts with `[encryption] This database was encrypted with the public development keys`. To move your data onto your own keys:

1. Generate keys and store them as described in [Encryption keys](#encryption-keys). If you keep your credentials, add the `active_record_encryption:` block to them. Don't edit or reuse the old keys.
2. Back up the database (`sqlite3 .backup`, or check that Litestream is current).
3. Stop the app so nothing reads or writes emails while the rows change: `bundle exec kamal app stop`.
4. Deploy: `bundle exec kamal deploy`. Before Puma starts, the web container re-encrypts every value written with the public keys and logs one line per column, for example `[encryption] Subscriber#email: 20005 rotated, 0 already current, 0 unreadable`. That takes a few seconds for 20,000 subscribers.
5. Check the log (`bundle exec kamal app logs -r web | grep encryption`). The `[encryption] This database was encrypted ...` error should be gone.

Lookups by email keep working after the rotation, because each email is re-encrypted the same way a new save would encrypt it.

You can also run the rotation by hand with `bin/rails encryption:rotate_from_public_keys` (for example with `kamal app exec`). It's safe to run more than once, since values already on your keys are left alone. If it reports unreadable values, those were written with keys that are neither yours nor the public ones. The task leaves them as they are and exits with an error.

If a large list makes the first boot slower than Kamal's `deploy_timeout`, the deploy fails and the batches that finished are kept. The next deploy picks up where the last one stopped.

`ALLOW_PUBLIC_ENCRYPTION_KEYS=1` lets production boot on the public keys with an empty database. Use it only for CI or a throwaway instance.

## Hardening checklist (skip at your own risk)

- [ ] Devise confirmable on new signups (currently optional)
- [ ] Rack-attack rate limits on auth endpoints
- [ ] Sentry / error tracking
- [ ] Off-host log shipping (Loki, Datadog, etc.)
- [ ] Server-side fail2ban for SSH
- [ ] Restrict GHCR registry push tokens to read-only on the server
- [ ] Rotate the `RAILS_MASTER_KEY` if it ever lands in chat / Slack / a screenshot

## I'm stuck

Read the source. The Kamal config is heavily commented; the Rails app follows BulletTrain conventions; the SES integration is in `app/services/ses/`. If you find a real bug, open an issue.
