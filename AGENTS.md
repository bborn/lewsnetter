# AGENTS.md

Instructions for AI coding agents (Claude Code, Cursor, Codex, etc.) working on this repo. Humans should read [`README.md`](README.md) instead.

## What this app is

Lewsnetter is an open-source email marketing platform on Rails 8 + BulletTrain, with a built-in MCP server and an in-app agent. The agent (powered by `ruby_llm`'s `acts_as_chat`) and external MCP clients share the same tool registry — anything the agent can do, an external client can do via `/mcp/messages`.

The fastest way to grok the architecture: read the design spec at [`docs/superpowers/specs/2026-05-15-mcp-and-in-app-agent-design.md`](docs/superpowers/specs/2026-05-15-mcp-and-in-app-agent-design.md). It's the source-of-truth for "why is it built this way."

## Contributing from outside (humans and agents)

Read [`CONTRIBUTING.md`](CONTRIBUTING.md) before opening an issue or pull request. Short version: a PR must close an open issue (`Fixes #N`), come from a fork with "Allow edits by maintainers" on, and its author must be on [`.github/APPROVED_CONTRIBUTORS`](.github/APPROVED_CONTRIBUTORS) or the PR gate closes it. Reproduce bugs with a failing test before fixing them, follow [`docs/filing-issues.md`](docs/filing-issues.md) for issues, use the PR template, and end agent-written issue and PR bodies with `> AGENT GENERATED`. Security problems go to private reporting ([`SECURITY.md`](SECURITY.md)), never a public issue.

## Codebase map

| Path | What's there |
|---|---|
| `app/mcp/` | MCP server: `Mcp::Server`, `Mcp::Tool::Base`, `Mcp::DoorkeeperAuth`, every tool under `tools/<group>/<verb>.rb`, markdown skills under `skills/` |
| `app/services/llm/configuration.rb` | Single source of truth for LLM keys/base URL/provider. All AI code reads this. |
| `app/services/chats/tool_adapter.rb` | Bridges `Mcp::Tool::Base` → `RubyLLM::Tool` for the in-app agent (so external MCP and in-app agent share one tool surface). |
| `app/services/ai/` | Two task-specific AI services (campaign drafter, post-send analyst). The `llm_*` MCP tools wrap these. |
| `app/services/campaign_renderer.rb` | Renders a campaign body for one subscriber: Liquid substitution → markdown → MJML → HTML → premailer-inlined. |
| `app/javascript/email_blocks/` | Emails made of blocks (`Campaign#body_blocks`): the block types, the rules and the MJML compiler. Plain ES modules with no framework, because the browser and Rails run the same files. |
| `app/javascript/email_blocks/agent.js`, `app/services/email_blocks/agent.rb` | What agents may do to a block email, and what they are told when an edit is refused. The `emails_*` and `brand_*` MCP tools go through it and save with `EmailBlocks::Autosave`. |
| `app/javascript/email_editor/` | The block email editor, a React page at `/account/campaigns/:id/editor`. `teams.email_builder_enabled` is about starting an email; one that exists always opens. `editor.js` holds the state, `canvas.js` draws the email, `autosave.js` saves it. The page and its saves go through `Account::Campaigns::EditorsController` and `EmailBlocks::Autosave`. |
| `app/services/email_blocks/editor_chat.rb`, `app/javascript/email_editor/{agent.js,agent_panel.jsx,ask_box.jsx,ideas.js}` | The agent beside the email in the editor: a column of its own, and a small box (`ask_box.jsx`) by the chosen block that asks in the same conversation. `ideas.js` picks what an empty conversation offers, without a model. `Chats::Runner` runs it as a chat with a `campaign_id`, with only the tools for emails and only that email to change. `EmailChannel` tells open editors that an agent saved an edit, from here or over MCP, and `carry` in `email_blocks/document.js` works it into what the person has. |
| `app/services/ai/{access,allowance}.rb`, `app/models/ai/` | Whether a team may use the AI, whose key pays, and what is left. Ask `AI::Access.new(team)` before calling the model and run the call in its `spend`, or it isn't counted. No limit unless one is set. `AI::Allowance#add` and `#take_back` are how bought AI comes and goes. A team's own key is an `AI::Key`; start every chat with `access.chat`, or give a saved one `access.context`, or it runs on the app's key. |
| `app/services/email_blocks.rb`, `lib/email_blocks/worker.mjs` | Runs those files for Rails in one long-lived Node process. An email is compiled once per campaign with its Liquid left in, then `CampaignRenderer` fills in each recipient. |
| `lib/email_library/`, `app/services/email_blocks/library.rb`, `app/javascript/email_blocks/library.js` | The templates a new email can start from: a JSON file each, drawings painted in the team's colors, photos in `public/email-templates`. Every picture is in `SOURCES.md` with its license; add only CC0 or our own. |
| `app/models/brand_kit.rb`, `app/javascript/brand_kit/` | How a team's block emails look (name, logo, colors, type, buttons), and the page that changes it. `EmailBlocks.brand_for` hands it to the compiler. |
| `lib/email_fonts.rb`, `lib/email_fonts/` | The web fonts of block emails, served at `/fonts/` on the host of the email's links. `build.py` makes the files; `WEB_FONTS` in `email_blocks/brand.js` names each with the similar font Gmail and Outlook show. Sent emails point at the files, so one in `published.txt` never changes or goes away. |
| `app/services/mjml_compiler.rb` | MJML to HTML for every other campaign, once per recipient, through `EmailBlocks::Compiler`: the shared Node process for quick emails, a process of its own for slow ones. Same output as the `mjml` command. |
| `app/services/email_inliner.rb` | Premailer, keeping the web font stylesheets it downloads so each is fetched once an hour, not once per recipient. |
| `app/controllers/signups/`, `app/services/signups/`, `app/jobs/signup_job.rb` | Sign-up forms (`teams.signup_forms_enabled`). The public pages at `/f/`, `/check/` and `/confirm/` never look an address up: `SignupJob` does whatever depends on it. See `docs/signup-forms.md`. |
| `app/channels/chat_channel.rb` | ActionCable channel for the in-app agent. Takes messages, answers and Stop, and makes the job. It never has the agent's tools. |
| `app/models/chat_reply.rb`, `app/jobs/{chat_reply,unfinished_replies}_job.rb`, `app/services/chats/` | The agent's replies run in the worker, in a process of their own. A `ChatReply` is one that waits or runs: it holds the limits, Stop, and the token of the run that may go on. `Chats::Runner` is a run, `Chats::Events` what the page hears. Test anything about restarts with two real processes (`test/support/reply_workers.rb`). |
| `app/models/{chat,message}.rb` | `acts_as_chat` / `acts_as_message` from `ruby_llm`. Since ruby_llm 2.0 the gem owns the model registry and tool calls (`RubyLLM::ActiveRecord::Model`, `RubyLLM::ActiveRecord::ToolCall`, tables `ruby_llm_*`). Don't add custom logic here unless necessary. |
| `app/controllers/well_known_controller.rb` | OAuth 2.1 RFC 8414 + 9728 metadata endpoints. |
| `app/controllers/oauth/registrations_controller.rb` | RFC 7591 dynamic client registration for MCP clients. |
| `config/initializers/ruby_llm.rb` | LLM key + gateway URL wiring. |
| `config/initializers/cloudflare_ai_gateway.rb` | Optional CF AI Gateway BYOK support. Self-contained — copy to support a different gateway. |
| `config/deploy.yml` | Kamal 2 production deploy config. |
| `docs/superpowers/specs/` | Design specs (the why). |
| `docs/superpowers/plans/` | Implementation plans, phase by phase (the how). |

## Setup

```sh
bin/setup       # installs Ruby/Node/SQLite/Redis/Chrome (macOS uses Homebrew)
bin/dev         # starts Puma, Solid Queue worker, esbuild --watch, Tailwind --watch
```

`bin/dev` uses `overmind`. If you see `overmind: it looks like Overmind is already running`, either tail the existing one (`overmind connect`) or kill it: `pkill -9 -f overmind && rm -f .overmind.sock`.

Default dev user: `qa@local.test` / `password123`.

## Tests

```sh
bin/rails test                          # everything
bin/rails test test/mcp/                # MCP-specific
bin/rails test test/services/           # service objects (incl. CampaignRenderer)
bin/rails test test/system/             # Capybara/Chrome system tests
node --test "test/javascript/*.test.mjs"  # block email rules and compiler (also run by the Rails suite)
```

The full suite passes on `master`, so treat any failure as new.

## Conventions

- **Commits:** Short imperative subject (`feat(mcp): ...`, `fix(agent): ...`, `docs: ...`). Body explains *why*, not what (the diff shows what). Co-author trailer is fine.
- **Branching:** The maintainer's flow is master-direct. Feature branches OK for big work, but merge with `--ff-only` to keep history linear. Push to master triggers GH Actions deploy via Kamal.
- **No `git push --force-with-lease` to master** without explicit user instruction.
- **Don't skip pre-commit hooks** (`--no-verify`). If a hook fails, fix the underlying issue.
- **Migrations that change a column:** SQLite rebuilds the table for most of them, and `lib/safe_table_rebuilds.rb` keeps that from clearing or deleting rows in the tables that point to it. Leave the transaction to Rails, and never write `DROP TABLE` as SQL.
- **Design system:** Read [`DESIGN.md`](DESIGN.md) before any visual change. Don't deviate without approval.
- **Models registry:** `bin/rails ruby_llm:load_models` seeds the LLM model registry (`ruby_llm_models`, ~1,700 rows on ruby_llm 2.x). The prod entrypoint (`bin/docker-entrypoint`) auto-seeds on first boot when the table is empty. In dev, run it manually after a fresh `db:prepare`.

## MCP tool development

Adding a new tool? Convention:
1. Create `app/mcp/tools/<group>/<verb>.rb` subclassing `Mcp::Tool::Base`.
2. Declare `tool_name` (snake_case, `<group>_<verb>` — fast-mcp strips dots), `description`, `arguments_schema` (JSON Schema).
3. Add `read_only` if the tool never changes data or sends anything. Tools without it need a token that may write: one granted only `mcp:read` gets `Unauthorized`.
4. Add `available_to { |team| ... }` if only some teams have what it works on. Other teams don't see the tool.
5. Implement `call(arguments:, context:)`. **Always scope to `context.team`** — never bare `Model.find(id)`. Use `find_by!(id: ...)` (BulletTrain's `ObfuscatesId` overrides `.find` with URL-style obfuscation; MCP clients send raw integers).
6. Return a JSON-serializable hash (symbol keys OK; the wrapper JSON-encodes).
7. Add a test at `test/mcp/tools/<group>/<verb>_test.rb` covering happy path, team-scoping, and one error case.

The tool is auto-loaded by `Mcp::Tool::Loader` at boot; no manifest to update.

## Deploy

Production runs Kamal 2 on a single Hetzner CPX21 in Ashburn (`178.156.185.100`). Container image is `bborn/lewsnetter` on GHCR.

```sh
git push origin master       # triggers .github/workflows/deploy.yml
# OR manually:
eval "$(mise activate bash)" && OP_ACCOUNT=bbornsztein.1password.com SECRETS_RUN_DESKTOP=1 secrets-run .kamal/deploy.env.tpl -- bundle exec kamal deploy   # secrets from 1Password; live Stripe key needs Bruno's Touch ID
```

Deploys take 6–7 minutes. Tail with `gh run list --workflow Deploy --branch master --limit 1`.

After a major dependency or migration change, you may need to re-seed the LLM model registry on prod:

```sh
ssh -i ~/.ssh/lewsnetter_deploy root@178.156.185.100 \
  "cid=\$(docker ps -q -f name=lewsnetter-web | head -1); docker exec \$cid bin/rails ruby_llm:load_models"
```

If the user says "deploy this," the procedure is: run tests locally, commit, push to master, watch the workflow, smoke `/mcp/messages` (`POST` with a Doorkeeper token + `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`) and the agent panel after it lands.

## Credentials

Edit:

```sh
EDITOR=vim bin/rails credentials:edit
```

The app also runs without this file: every value has an environment setting, listed in [`docs/self-hosting.md`](docs/self-hosting.md#running-without-the-credentials-file). `lib/service_settings.rb` reads the ones for system email and uploads.

Expected shape:

```yaml
llm:
  provider: anthropic                # or "cloudflare" if using AI Gateway
  api_key: sk-ant-...
  default_model: claude-sonnet-4-6
  base_url: https://gateway.ai.cloudflare.com/v1/<acct>/<gw>/anthropic   # optional
  cf_aig_token: cfut_...                                                 # optional, for CF gateway BYOK
  monthly_limit_per_team: "..."                                          # optional, dollars; also monthly_limit_all_teams, limit_notes_to

anthropic:
  api_key: sk-ant-...   # legacy fallback (Llm::Configuration reads either)

active_record_encryption:   # from `bin/rails db:encryption:init`; required in production
  primary_key: ...
  deterministic_key: ...
  key_derivation_salt: ...

system_mail:
  access_key_id: AKIA...
  secret_access_key: ...
  region: us-east-1
  from: system@yourdomain.com

cloudflare:
  r2_uploads:
    access_key_id: ...
    secret_access_key: ...
    bucket: ...
    endpoint: https://<acct>.r2.cloudflarestorage.com
    email_media_bucket: ...   # optional, lewsnetter-email-media if left out
```

Per-team SES creds are stored in `Team::SesConfiguration` (Rails 7 `encrypts`), not in `credentials.yml.enc`.

Active Record encryption keys (`Team::SesConfiguration`'s AWS keys, `Subscriber#email`, `Suppression#email`, `Signup#email`, `AI::Key#api_key`) come from `active_record_encryption.{primary_key,deterministic_key,key_derivation_salt}` in credentials, or the `AR_ENCRYPTION_PRIMARY_KEY` / `AR_ENCRYPTION_DETERMINISTIC_KEY` / `AR_ENCRYPTION_KEY_DERIVATION_SALT` env vars. Generate them with `bin/rails db:encryption:init`. Development and test fall back to the public keys in `lib/active_record_encryption_keys.rb`. Any other environment refuses to boot on those unless the database already holds data under them (then it boots, logs an error each boot and reports to Sentry) or `ALLOW_PUBLIC_ENCRYPTION_KEYS=1` is set on an empty database. The check is skipped for the Docker asset build (`SECRET_KEY_BASE_DUMMY`) and generators. Once real keys are set, `app:boot_backfills` re-encrypts leftover public-key data on web boot (`encryption:rotate_from_public_keys`). The procedure is in `docs/self-hosting.md` under "Rotating off the public encryption keys". Never load `ActiveRecord::Encryption` from an initializer before the keys are assigned: Rails reads the encryption config the moment that module loads.

## Common operations

```sh
# Mint an MCP token for a user (e.g. for Claude Desktop manual config)
bin/rails runner '
  user = User.find_by!(email: "you@example.com")
  app  = Platform::Application.find_or_create_by!(name: "MCP — manual") do |a|
    a.user = user; a.team = user.current_team
    a.uid = SecureRandom.hex(8); a.secret = SecureRandom.hex(16)
    a.redirect_uri = "urn:ietf:wg:oauth:2.0:oob"
  end
  print Doorkeeper::AccessToken.create!(
    resource_owner_id: user.id, application: app,
    scopes: "read write delete", token: SecureRandom.hex
  ).token
'

# Inspect the live MCP tool registry
curl -s -X POST https://your-domain.com/mcp/messages \
  -H "Authorization: Bearer <token>" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | jq '.result.tools | length'

# Watch agent telemetry on prod
ssh root@<server> 'docker logs lewsnetter-web 2>&1 | grep "\[mcp\]\|\[chat\]\|\[agent\]"'
```

## Hard rules

- **Never send a real campaign without explicit human authorization.** The agent has a `campaigns_send_now` tool. If the user is testing or exploring, suggest `campaigns_send_test` (sends one to themselves) instead.
- **Never push to `master` with failing CI tests** unless the user explicitly says to (and you've explained why CI is failing).
- **Never edit `db/schema.rb` directly** — generate a migration and run it.
- **Never bake secrets into committed files.** Credentials go in `config/credentials.yml.enc`. ENV vars on prod go in `~/.kamal/secrets`.
- **Never delete migrations after they've shipped to prod.** Add a new one to undo.

## Where to ask for help

- Architecture questions: read the spec in `docs/superpowers/specs/`.
- "Why was this built this way": check git blame and the corresponding plan doc in `docs/superpowers/plans/`.
- Stuck: open an issue.
