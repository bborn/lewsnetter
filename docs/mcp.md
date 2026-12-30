# MCP — using Lewsnetter from an agent

Lewsnetter exposes a [Model Context Protocol](https://modelcontextprotocol.io) server. An agent can manage subscribers, segments, templates, sender addresses and campaigns through it, and edit sequences, with the same authorization as the web app. Some settings (connecting Amazon SES, the suppression list, CSV upload, invitations) are only in the web app.

This is the wedge. If you're building an agent that needs to send email — Lewsnetter is the only platform designed for that workflow from the ground up rather than retrofitted.

## Connecting

The MCP endpoint is at `/mcp/messages` (HTTP) on your Lewsnetter host.

**OAuth 2.1 with Dynamic Client Registration (RFC 7591)** — Claude Desktop, Cursor, Codex, and any MCP-compliant client can register themselves. From the client's side, it's just "Add a server: https://app.lewsnetter.dev/mcp/messages" — the OAuth dance happens automatically and the user signs in once.

For programmatic use (your own scripts, agents you run yourself), use a personal access token:
1. Sign in to Lewsnetter
2. **Developers → Sync setup** — generate a token
3. Send it as `Authorization: Bearer <token>` on requests to `/mcp/messages`

## Tools

Source of truth: `app/mcp/tools/`. Names are `<group>_<verb>`, and ids are integers. They're grouped by domain:

| Domain | Tools |
|---|---|
| **Subscribers** | `subscribers_list`, `subscribers_get`, `subscribers_find_by_external_id`, `subscribers_count`, `subscribers_create`, `subscribers_update`, `subscribers_bulk_upsert`, `subscribers_delete` |
| **Campaigns** | `campaigns_list`, `campaigns_get`, `campaigns_create`, `campaigns_update`, `campaigns_delete`, `campaigns_schedule`, `campaigns_send_now`, `campaigns_resume_send`, `campaigns_cancel_resume`, `campaigns_send_test`, `campaigns_postmortem` |
| **Designed emails** | `emails_create`, `emails_read`, `emails_edit`, `emails_preview`, `emails_block_guide`, `emails_templates` (campaigns made of blocks; only for teams with the block email editor) |
| **Brand** | `brand_get`, `brand_update` (how the team's designed emails look; same teams) |
| **Segments** | `segments_list`, `segments_get`, `segments_create`, `segments_update`, `segments_delete`, `segments_count_matching`, `segments_sample_matching` |
| **Email templates** | `email_templates_list`, `email_templates_get`, `email_templates_create`, `email_templates_update`, `email_templates_delete`, `email_templates_render_preview` |
| **Sender addresses** | `sender_addresses_list`, `sender_addresses_get`, `sender_addresses_create`, `sender_addresses_verify` |
| **Events** | `events_track`, `events_bulk_track`, `events_list_for_subscriber` (custom subscriber events you segment on) |
| **Sequences** | `sequences_list`, `sequences_stats` (enrollment counts + per-step funnel; read-only), `sequences_import_intercom` (drafts only), `sequences_update` (status, exit/goal/trigger segment, re-entry, transactional), `sequence_steps_get` (a sequence's steps: subject, body, delay; read-only), `sequence_steps_update` (one step's subject, body, delay), `sequences_set_enabled` (the team's Sequences flag) |
| **Sign-up forms** | `signup_forms_list`, `signup_forms_get` (with the code for the team's own site), `signup_forms_create` (makes a draft), `signup_forms_update`, `signup_forms_send_test` (to yourself), `signup_forms_stats` (views, sign-ups and confirmed in 30 days; read-only), `signup_forms_publish`, `signup_forms_unpublish`. See [sign-up forms](signup-forms.md). A team they are turned off for doesn't see these |
| **Team** | `team_get_current`, `team_update_settings` (hours between marketing emails), `team_custom_attribute_schema` (attributes you can segment on), `team_list_companies` |
| **LLM** | `llm_draft_campaign`, `llm_analyze_send` (need an LLM key on the instance) |

### Example tool: `subscribers_list`

```json
{
  "name": "subscribers_list",
  "arguments": {
    "subscribed": true,
    "query": "acme",
    "limit": 100,
    "offset": 0
  }
}
```

Returns matching subscribers, paginated. To see who a segment matches, use `segments_sample_matching`. Read the tool source for the full schema:

```sh
cat app/mcp/tools/subscribers/list.rb
```

### Example tool: `campaigns_send_now`

```json
{
  "name": "campaigns_send_now",
  "arguments": {
    "id": 789
  }
}
```

Sends a previously-drafted campaign immediately. The agent picks the campaign; the rendering, segment resolution, and SES dispatch happen server-side.

## Agent recipes

### 1) Daily summary

Run on a schedule. Posts a brief to wherever you read it (Slack, your inbox, your own dashboard).

```
Every weekday at 9am:
  1. subscribers_count(subscribed: true) → contacts you can mail
  2. campaigns_list(status: "sent") → pick yesterday's
     → for each, campaigns_postmortem(id) for open/click/bounce stats
  3. sequences_stats(id) → how each active sequence is doing
  4. Compose a summary, send to me
```

### 2) Drip campaigns

Use native [Sequences](sequences.md): Lewsnetter enrolls subscribers and sends
each step on schedule. An agent starts one by tracking the event it waits for:

```
When a trial starts:
  events_track(external_subscriber_id: "user-42", name: "trial_started")
```

### 3) Design an email with a person

For teams with the block email editor. The agent and the person work on the same
draft: the agent through these tools, the person in the editor.

```
Prompt: "Make this week's email like the last one, about the new glaze class."

Agent:
  1. campaigns_list(status: "sent") → find the last one
  2. emails_block_guide(types: [...]) → how each block works, and what makes a good email
  3. emails_create(subject: "...", copy_from: 789) → a new draft in the team's brand
  4. emails_edit(id, revision, ops) → change the blocks; before_sending says what is missing
  5. emails_preview(id) → read it as someone we know nothing about
  6. campaigns_send_test(id) → a copy to the operator
  7. Give them open_in_editor, to change what they like and send it
```

Every edit names the `revision` it was made from. If the person changed the email
since, nothing is saved and the agent gets their version to work from. Once an
email is scheduled, only a person can change it.

### 4) Compose + send from a spec

```
Prompt: "Draft a release-notes email about our new search feature.
Audience: brand-tier customers active in the last 30 days. Send tomorrow at 10am ET."

Agent:
  1. segments_list → find the "brand-tier active 30d" segment, or:
  2. segments_create → build one if missing
  3. segments_count_matching → confirm size before composing
  4. campaigns_create → draft Markdown body
  5. campaigns_send_test → preview to the operator
  6. campaigns_schedule(id, scheduled_for: tomorrow 10am ET)
```

The agent owns the workflow. Lewsnetter owns the primitives.

## Permissions

The MCP token inherits the user's team membership and role. An agent can do exactly what its user can do — no more. CanCanCan abilities apply identically.

## Webhooks (outgoing)

If you want your agent to react to events Lewsnetter generates (campaign sent, subscriber bounced, etc.), set up an outgoing webhook in **Developers → Webhooks**. POST destinations get JSON payloads when events fire. Your agent can react in real time instead of polling.

## Limitations

- **No streaming yet.** All tool responses are single JSON payloads. Long operations (big bulk imports) block until done.
- **No tool-level rate limiting yet** — please don't hammer `subscribers_bulk_upsert` in a tight loop.
- **No multi-tenant agent token scoping** — a token is bound to one team. If your agent needs to act across multiple teams, request a token per team.

## Reading the source

The MCP server lives at `app/mcp/`. Entry point: `app/mcp/server.rb`. Each tool is a class in `app/mcp/tools/<domain>/<verb>.rb` — the file IS the schema + the implementation. Reading the source for any tool is faster than reading docs about it.
