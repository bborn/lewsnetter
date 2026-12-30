# Setting up Amazon SES

Lewsnetter sends every campaign through **your own AWS Simple Email Service account**. There is no shared sending pool, no per-message markup, and no middle-man hop. You bring the AWS keys, you own the sender reputation, and you pay AWS directly: $0.16 per thousand emails on the Essentials plan that new accounts start on, or $0.10 if you switch to à la carte, plus a data charge of $0.12 per GB ([AWS pricing](https://aws.amazon.com/ses/pricing/), checked December 2026).

## Why BYO-SES

- **Deliverability is yours to keep or lose.** A shared sending IP means one customer's spam complaint hurts everyone on it. With your own SES identity, your warmup, your bounces, and your engagement signals stay on a domain you control.
- **You own the contract with AWS.** No vendor lock-in on the most expensive line item (sending). If you stop using Lewsnetter, your sending infrastructure keeps working.
- **Cost.** SES is one of the cheapest ways to send: $0.10 per 1,000 emails à la carte, $0.16 on the Essentials plan.
- **Compliance.** Bounce and complaint webhooks land directly in your AWS account before they ever touch Lewsnetter. SNS topic, your subscription, your retention.

The tradeoff: you have to do the AWS setup. This document walks you through it once.

## AWS prerequisites

- An AWS account. Use the root account once to create an IAM user, then never log in as root again.
- A region. **`us-east-1` (N. Virginia)** is the default — it has the largest daily quota out of the gate and the cheapest egress for North American sends. If most of your subscribers are in Europe, pick `eu-west-1` (Ireland) or `eu-central-1` (Frankfurt). The region you pick is where SES will sign your messages; you cannot move identities between regions without re-verifying.
- A domain you can edit DNS for (you'll add CNAMEs).

## Step 1 — Create an IAM user for Lewsnetter

Open the [IAM Users console](https://console.aws.amazon.com/iam/home#/users) and create a new user — name it something obvious like `lewsnetter-ses`. **Do not give it console access.** This user only needs programmatic credentials.

Attach the following inline policy. This is the minimum surface Lewsnetter actually calls (verified against `app/services/ses/` — we do not use any SES or SNS action not listed here). Note: this policy also covers the one-click SNS auto-wire flow (see Step 5), so SES sending *and* bounce/complaint webhook setup work out of the box:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "ses:SendEmail",
      "ses:SendRawEmail",
      "ses:GetAccount",
      "ses:GetSendQuota",
      "ses:ListEmailIdentities",
      "ses:CreateEmailIdentity",
      "ses:GetEmailIdentity",
      "ses:DeleteEmailIdentity",
      "ses:PutEmailIdentityConfigurationSetAttributes",
      "ses:PutEmailIdentityFeedbackAttributes",
      "ses:CreateConfigurationSet",
      "ses:GetConfigurationSet",
      "ses:DescribeConfigurationSet",
      "ses:ListConfigurationSets",
      "ses:CreateConfigurationSetEventDestination",
      "ses:UpdateConfigurationSetEventDestination",
      "ses:GetConfigurationSetEventDestinations",
      "ses:PutConfigurationSetDeliveryOptions",
      "sns:CreateTopic",
      "sns:GetTopicAttributes",
      "sns:Subscribe",
      "sns:ListSubscriptionsByTopic"
    ],
    "Resource": "*"
  }]
}
```

**If you set up Lewsnetter before this version,** your existing IAM user is missing the SNS + configuration-set actions. Edit your IAM policy to match the JSON above (no need to rotate keys). Without the new actions, the **Set up SNS automatically** button on the Email Sending page will return an `AccessDenied` from AWS.

Lewsnetter's SES code is in `app/services/ses/`. The actions above cover everything in `client_for.rb`, `identity_checker.rb`, `identity_creator.rb`, `domain_identity_checker.rb`, `domain_identity_creator.rb`, `verifier.rb`, `test_sender.rb`, `sns_auto_wire.rb`, and `feedback_forwarding.rb`. If you grant a broader policy (like the AWS-managed `AmazonSESFullAccess` + `AmazonSNSFullAccess`), it works but is overprovisioned.

## Step 2 — Generate an Access Key

With the user selected:

1. Open the **Security credentials** tab.
2. Under **Access keys**, click **Create access key**.
3. Pick **Other** as the use case.
4. AWS will display the Access Key ID and Secret Access Key **once**. Copy both immediately — you cannot recover the secret later.

You will paste these into Lewsnetter in the next step. Treat them like a database password: stored encrypted at rest (`encrypts :encrypted_access_key_id, :encrypted_secret_access_key` on `Team::SesConfiguration`), never logged, never displayed back to you.

## Step 3 — Connect SES inside Lewsnetter

In the app, navigate to **Email Sending → Setup** (route: `account_team_setup_email_sending_path`, i.e. `/account/teams/:team_slug/email_sending/setup`). The four-step wizard:

1. **Credentials.** Paste the Access Key ID + Secret + region. Click **Verify with AWS**. Lewsnetter calls `Ses::Verifier` under the hood — it runs `GetAccount` to confirm the keys work, reads your current send quota, and lists any verified identities already on the account. If anything is wrong (bad key, wrong region, quota exhausted), you'll see the AWS error message inline.
2. **Domain.** Enter the domain you want to send from (e.g. `mail.yourbrand.com` or just `yourbrand.com`). Lewsnetter calls `Ses::DomainIdentityCreator`, which asks SES to provision an Easy DKIM identity (2048-bit RSA). SES returns three DKIM token names; Lewsnetter shows you the three CNAME records you need to add to your DNS.
3. **Verify DNS.** Add the three CNAMEs to your DNS provider. They look like:

   ```
   <token1>._domainkey.yourbrand.com  CNAME  <token1>.dkim.amazonses.com
   <token2>._domainkey.yourbrand.com  CNAME  <token2>.dkim.amazonses.com
   <token3>._domainkey.yourbrand.com  CNAME  <token3>.dkim.amazonses.com
   ```

   The wizard polls `Ses::DomainIdentityChecker` every few seconds. When all three CNAMEs propagate and SES verifies them, the domain flips to `verified` and Lewsnetter auto-provisions `noreply@yourbrand.com` as your first sender address.
4. **Test send.** Lewsnetter sends a real, signed test email through your SES to the inbox of your choice via `Ses::TestSender`. If you receive it, you're done.

DNS propagation usually completes in minutes if you're on Cloudflare/Route53, but can take up to 48 hours on slower registrars. The wizard keeps polling — you can close the tab and come back.

## Step 4 — Get out of the SES sandbox

**This is the step everyone forgets.** By default, every new AWS account is in the SES **sandbox**:

- You can only send to verified email addresses (every recipient must verify themselves first).
- You're capped at 200 emails per 24h, 1 per second.

To send to your actual subscriber list you need to request production access:

1. In the AWS Console, go to **Amazon SES → Account dashboard** in the region you set up.
2. Click **Request production access** (top-right banner).
3. Fill out the form. AWS wants:
   - **Mail type:** Marketing (for newsletters) or Transactional (for system mail).
   - **Website URL:** Your domain.
   - **Use case description:** One paragraph explaining what you'll send. Be specific — "marketing emails to subscribers who opt in via a double opt-in form on our website. Bounces and complaints handled via SNS. Hard bounces auto-unsubscribed." AWS rejects vague descriptions.
   - **Compliance:** Confirm you only send to people who explicitly subscribed. Lewsnetter won't send a marketing email that has no unsubscribe link or postal address, and it adds one-click unsubscribe headers to each one.
4. Submit. Approval usually takes **24 hours**, sometimes 1-3 days. Approval is per-region — if you later add a second region, you'll need to request again there.

Once approved your daily quota jumps from 200 to 50,000 (and grows automatically as you send healthy mail). The Lewsnetter sending settings page will show the new quota.

### Campaigns bigger than the daily quota

Amazon counts what the account sent in the last 24 hours and refuses everything above the quota, sequences included. So Lewsnetter asks Amazon how much is left before a campaign starts, and doesn't start one that doesn't fit. The campaign page then offers **Send over N days**: as much a day as the account may send, keeping 10% free for sequences and test sends. Each part goes out by itself, 24 hours after the one before, and nobody gets the campaign twice. **Pause** stops that. A campaign with a date still to come offers **Schedule for (date), over N days** in the same way, when it is bigger than a whole day's quota. Agents pass `spread_over_days: true`.

## What every marketing email must have

Lewsnetter checks this before a campaign or sequence step goes out, and again for each email it renders:

- **An unsubscribe link.** Put `{{unsubscribe_url}}` in the template or the body, for example `<a href="{{unsubscribe_url}}">Unsubscribe</a>`.
- **A postal address.** Save it under **Email Sending** (or with the `team_update_settings` MCP tool) and it's added at the end of any marketing email that doesn't already show it. Use `{{sender_postal_address}}` to place it yourself. A US address typed into the template also counts. For an address in another country, save it in the settings.

If one is missing, the send is stopped with a message saying what to fix. A campaign goes back to draft (a resumed one stays failed), and people in a sequence wait on their step until it's fixed.

Marketing emails also carry the `List-Unsubscribe` and `List-Unsubscribe-Post` headers, so Gmail, Yahoo and Apple Mail can show their own unsubscribe button. Sequences marked transactional skip the check and the headers.

A team without SES credentials can't send. In development and test, sends are logged instead of mailed.

## What domain verification actually does

When you verify a domain with Easy DKIM (the flow above), SES generates a 2048-bit RSA keypair, holds the private key, and gives you three public selector tokens. You publish those tokens as CNAMEs in your DNS. From that point:

- Every email Lewsnetter sends through SES is **signed** with that private key.
- Receiving mail servers (Gmail, Outlook, etc.) fetch the public key via the CNAME chain and verify the signature.
- A valid DKIM signature on a domain you own is the single largest deliverability signal. Without it, you're going to spam.

The verification also covers every address on that domain. You can add `hello@yourbrand.com`, `news@yourbrand.com`, etc. as sender addresses in Lewsnetter without re-verifying — `Ses::IdentityChecker` recognizes domain-verified senders and marks them `domain_verified` automatically.

## FAQ

**Can I use SES credentials I already have for another app?**
Yes. Lewsnetter stores credentials per-team, so you can paste keys from an existing IAM user as long as they have the policy actions listed above. The wizard's verification step is non-destructive — it just reads your account state.

**What happens to bounces and complaints?**
SES reports them to Lewsnetter once the topics of Step 5 are set up. A hard bounce or a complaint unsubscribes the person and puts the address on the team's suppression list. Soft bounces on 3 campaigns in a row (`SOFT_BOUNCE_SUPPRESSION_THRESHOLD`) put it on the list too. An automatic reply, such as an out-of-office, counts as delivered: SES calls it a soft bounce, but the email arrived.

**Why do I get mail from MAILER-DAEMON@amazonses.com?**
SES mails the sender a copy of every bounce, complaint and automatic reply until that is turned off. Lewsnetter turns it off for the team's domain and sender addresses once SES reports bounces and complaints to it (Step 5, option A), and leaves other identities in your AWS account alone. If you still get them:

1. Add `ses:PutEmailIdentityFeedbackAttributes` and `ses:GetConfigurationSetEventDestinations` to your IAM policy (Step 1).
2. Click **Set up SNS automatically** on the Email Sending page, or check a sender address again.
3. Look in the worker's log for `[Ses::FeedbackForwarding]`. It says why the notices were left on. They stay on until bounces and complaints reach the address in `BASE_URL`.

Email that another app sends from the same domain or address without this configuration set keeps its notices: SES goes on mailing them whenever it has no other way to report a bounce ([AWS](https://docs.aws.amazon.com/ses/latest/dg/monitor-sending-activity-using-notifications-email.html#monitor-sending-activity-using-notifications-email-disabling)). To turn the notices back on, use **Email feedback forwarding** on the identity's page in SES, but Lewsnetter turns it off again at the next check.

## Step 5 — Wire SNS event publishing (Bounce + Complaint + Delivery)

For richer per-campaign stats (delivered counts, not just bounce/complaint), have SES publish events to an SNS topic that Lewsnetter subscribes to. Two equivalent wirings work — pick one:

### Option A — Configuration Set Event Destinations (recommended)

Cleanest. One SNS topic receives everything for all sends from this configuration set.

1. In SES → **Configuration sets**, open `lewsnetter-default` (created automatically the first time you connect; you can rename it in the Email Sending settings).
2. Add an **Event destination** of type **SNS**.
3. Pick (or create) an SNS topic — e.g. `lewsnetter-ses-events`.
4. Check the events you care about. For Lewsnetter, enable at minimum:
   - **Send** (acknowledgment SES accepted the message — optional, useful for debugging)
   - **Delivery** (SES handed off to the receiving MTA — drives the "Delivered" stat)
   - **Bounce**
   - **Complaint**
   - **Reject** (when SES refuses content — virus, blocked address, etc.)
5. **Leave the "Open" and "Click" event types unchecked.** Lewsnetter does open + click tracking *client-side* (injects its own pixel and rewrites links to a per-campaign redirect endpoint). If you also enable SES-side tracking, you'll double-count opens and SES will rewrite link domains under `r.us-east-1.awstrack.me` — which weakens deliverability for branded links *and* gives you two parallel sets of click stats that disagree.
6. Subscribe your Lewsnetter webhook to the topic:
   - Protocol: **HTTPS**
   - Endpoint: `https://<your-lewsnetter-host>/webhooks/ses/sns`
   - SNS will POST a `SubscriptionConfirmation` to that URL; Lewsnetter auto-confirms it.
7. Paste the topic ARN into both the **Bounce topic ARN** and **Complaint topic ARN** fields on the Email Sending settings page (same ARN for both — the controller dispatches by event type, not topic). The single-topic shape works because routing back to the right tenant is keyed on the ARN.

### Option B — Legacy "SES Notifications" per identity

Older approach. SNS topic per identity (`yourdomain.com`), per event type — so usually two topics minimum (Bounce + Complaint). Set these up under SES → **Verified identities → your domain → Notifications**. Subscribe Lewsnetter to each topic individually and paste each ARN into its matching field on the Email Sending settings page.

Either wiring works, with one difference: only option A settles emails SES never answered for ("Not confirmed"). Lewsnetter puts the number of its own record on each email as a message tag named `delivery`, and SES leaves tags out of option B's notifications. Lewsnetter's SNS webhook (`app/controllers/webhooks/ses/sns_controller.rb`) parses both shapes — the legacy form uses `notificationType` and the event-publishing form uses `eventType`.

**Can I send from multiple domains?**
Not from a single team — Lewsnetter's UI assumes one verified domain per team. You can work around this by creating multiple teams, each with its own SES configuration. Multi-domain-per-team is a known gap.

**The wizard says my domain is "pending" but I added the CNAMEs hours ago.**
Run `dig <token1>._domainkey.yourbrand.com CNAME` and confirm it returns the SES target. If it doesn't, check your DNS provider for typos (the underscore before `_domainkey` is mandatory). If it does, click **Re-check with SES** in the wizard — `Ses::DomainIdentityChecker` will pull fresh status from AWS.

**How fast does it send?**
Amazon limits how many emails an account may send per second, and per 24 hours. Lewsnetter reads both limits when a campaign starts (and once an hour for sequences) and sends at 80% of the per-second one. Teams that use the same AWS account and region share it, and so do their campaigns, sequences and test sends. If something else sends through the account too and Amazon says it's too fast, Lewsnetter halves its speed and climbs back over ten minutes.

At most two campaigns go out through one AWS account at a time, and six in all. More wouldn't be faster, because they'd share the same speed. The next one starts by itself when another has finished. Sequences hand out at most 1,500 emails a minute for the whole site. Setting `JOB_CONCURRENCY` higher starts more worker processes, which use more memory, but doesn't raise any of these numbers.

**My SES account is suspended. Now what?**
AWS suspends accounts with high bounce rates (>5%) or complaint rates (>0.1%). The fix is the same in any system: pause sending, clean your list (remove unengaged addresses), respond to the AWS reviewer's email explaining what happened and what you'll do differently, and request reinstatement. Lewsnetter cannot help with reinstatement — this is between you and AWS.

**Can I use a non-AWS SMTP relay (SendGrid, Postmark, Mailgun)?**
Not currently. The sending path is hardcoded to `aws-sdk-sesv2`. Adding an alternative provider is a few hundred lines in `app/services/ses_sender.rb` and friends — happy to merge a PR.
