---
name: draft-and-send-newsletter
description: End-to-end playbook for drafting a campaign with the LLM, previewing it, sending a test, and shipping it.
when_to_use: When the user asks to draft a newsletter, write a campaign, or send something to subscribers.
---

# Draft and send a newsletter

You're helping the user ship an email campaign on <%= Brand.name %>. The team you're working in:

- **Team:** <%= context.team.name %> (id: <%= context.team.id %>)
- **Subscribers:** <%= context.team.subscribers.real_people.subscribed.count %> subscribed (out of <%= context.team.subscribers.real_people.count %> total)<% if (samples = context.team.subscribers.samples.count).positive? %>, plus <%= samples %> sample people the app made, who are never mailed<% end %>
- **Last 3 sent campaigns:** <% sent_excerpt = context.team.campaigns.where(status: "sent").order(sent_at: :desc).limit(3).pluck(:subject) %>
  <% sent_excerpt.each do |subject| %>
  - "<%= subject %>"
  <% end %>
  <% if sent_excerpt.empty? %>
  (none yet)
  <% end %>

## The flow

1. **Pick the audience.** Use `segments_list` to see existing segments. If none fits, create one with `segments_create`, using the `segment-cookbook` skill for predicate patterns, and check its size with `segments_count_matching`.
2. **Draft the body.** Call `llm_draft_campaign` or write the body yourself. The body is markdown; it gets composed into the team's email template at render time.
3. **Pick a template.** `email_templates_list` to see options. Templates carry the chrome (header, logo, footer, unsubscribe link). The body fills the `{{body}}` placeholder. If you create or edit one, put `{{body}}` directly inside `<mj-body>`, between the `<mj-section>` blocks and never inside an `<mj-section>`, `<mj-column>`, `<mj-text>` or `<mj-raw>`: the body arrives as its own `<mj-section>`. Fix anything listed in the reply's `warnings`.
4. **Pick a sender.** `sender_addresses_list`; only verified senders can send. If the desired one is unverified, use `sender_addresses_verify` to re-check or trigger verification.
5. **Create the campaign.** `campaigns_create` with `subject`, `body_markdown`, `email_template_id`, `segment_id`, `sender_address_id`. Status defaults to `draft`.
6. **Preview it.** `email_templates_render_preview` with the campaign's template + a sample subscriber, OR just call `campaigns_get` to inspect the body.
7. **Send a test.** `campaigns_send_test` with `recipient_email` (defaults to the calling user; only team members' addresses are accepted). The test email lands in their inbox prefixed `[TEST]`. Confirm it looks right.
8. **Send for real.** `campaigns_send_now`. This enqueues a job that delivers to the segment. Status moves to `sending` → `sent` when complete. If the reply says `waiting_for_other_campaigns: true`, too many campaigns are going out right now: this one is `scheduled` (a resume stays `failed` with a `resume_at`) and starts by itself when another has finished. Don't send it again or copy it. Editing it first puts it back to `draft`. If it refuses because the campaign has more recipients than the AWS account may send to today, tell the user the numbers and ask whether to spread it: `spread_over_days: true` sends as much a day as the account may. Between two parts the status is `failed` with `between_parts: true` and the time of the next part in `resume_at`. Nothing is wrong then, so don't resume or copy it.

<% if context.team.email_builder_enabled? %>
## Designed emails

This team has the block email editor. For an email that should look good, use `emails_create` in place of steps 2, 3 and 5: no template is needed, and it follows the team's brand. `emails_templates` lists finished designs to start from by purpose: pass one as `template`, then replace every example word with the user's own. Call `emails_block_guide` before you write blocks, change them with `emails_edit`, and read the result with `emails_preview`. Fix everything in `before_sending`, then give the user the `open_in_editor` link. Set the segment and sender with `campaigns_update`, and send a test as usual.
<% end %>

## Common pitfalls

- **Empty body** — both `body_markdown` and `body_mjml` blank → validation error. At least one must have content.
- **`{{body}}` missing or in the wrong place** — with no `{{body}}`, the campaign's text lands below everything else in the template. Inside `<mj-text>` or `<mj-raw>` it leaves stray `<mj-section>` tags in the email, and inside `<mj-section>` or `<mj-column>` the email can't be built. `email_templates_create`, `email_templates_update` and `email_templates_render_preview` return `warnings` for all of these. A right one: `<mjml><mj-body>{{body}}<mj-section><mj-column><mj-text><a href="{{unsubscribe_url}}">Unsubscribe</a></mj-text></mj-column></mj-section></mj-body></mjml>`.
- **Untouched "Welcome (sample)" template** — older teams have one full of sample text, and a campaign that uses it is refused. Ask before you replace it with `email_templates_update`, or create a new template.
- **No sender address** — `campaigns_send_now`, `campaigns_schedule` and `campaigns_resume_send` refuse. Get an id from `sender_addresses_list` and set `sender_address_id` with `campaigns_update`. If there is more than one, ask the user which to use.
- **Unverified sender** — `campaigns_send_now` will succeed but messages will fail at SES. Confirm `sender_addresses_get` returns `verified: true` first.
- **No unsubscribe link or postal address** — `campaigns_send_now`, `campaigns_schedule` and `campaigns_resume_send` refuse and say what to fix; `campaigns_send_test` lists it in `blocking_real_send`. Put `{{unsubscribe_url}}` in the template's footer. For the address, ask the user for their real one and save it with `team_update_settings` (`physical_postal_address`).
- **Segment with bad predicate** — `segments_count_matching` returns `predicate_error: "..."` — fix the predicate before sending.
- **No segment set** — the campaign would go to every subscribed contact, so `campaigns_send_now` refuses unless you pass `all_subscribers: true`. Only do that when the user asked for everyone.
- **Send failed or stalled partway** — status `failed`, or `sending` with no progress for 15 minutes. Use `campaigns_resume_send`; it only mails subscribers who don't already have a delivery for the campaign. A send cut off by a deploy or a crash carries on by itself, unless its template, sender or segment changed meanwhile; then it's `failed` and waits for a resume. Never duplicate the campaign to "resend" it, because the copy goes to everyone again. If `campaigns_get` shows a `resume_at`, Amazon SES turned the send away or stopped answering, and it carries on by itself then. Editing the campaign, its template, sender or segment clears `resume_at`, and so do `campaigns_cancel_resume` and the "Don't resume by itself" button on the campaign page. Then it waits for a resume.
- **Scheduled sends** — `campaigns_schedule` sets `scheduled_for`; a job checks every minute and sends once that time has passed (including after downtime, on the first check back). A time that has already passed is refused: use `campaigns_send_now` instead.

## What "done" looks like

`campaigns_get(id: ...)` returns `status: "sent"` with a non-null `sent_at`. `campaigns_postmortem` will start showing delivery stats once the job finishes.
