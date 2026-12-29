# Sequences

Automated multi-step email flows (the Intercom Series replacement). A
sequence has a trigger, an ordered list of steps (each an email with a wait),
and optional exit and re-entry rules.

## Turning it on

Sequences are gated per team by `teams.sequences_enabled` (off by default).
With the flag off the UI 404s, nothing enrolls and nothing sends, whatever a
sequence's own status says.

- Avo: Teams → edit → **Sequences enabled**.
- Console: `Team.find(id).update!(sequences_enabled: true)`.
- MCP: `sequences_set_enabled` with `enabled: true` (the token's team). `sequences_update`
  sets a sequence's status and segments; activating still needs a sender address.

## How a subscriber moves through

1. **Enroll.**
   - *Event trigger*: a tracked event (`POST /api/v1/teams/:team_id/events/track`,
     or `LewsnetterRails.track`) with the sequence's event name enrolls the
     subscriber. Events whose `occurred_at` is more than 24 hours old don't
     enroll, so backfills don't fire sequences.
   - *Segment trigger*: `SegmentEnrollmentSweepJob` runs hourly and enrolls
     everyone who matches the trigger segment.
   - *Form trigger*: picked on a [sign-up form](signup-forms.md), it enrolls
     whoever confirms their address there. Several forms can start the same
     sequence.
2. **Wait, then send.** Step 1's wait counts from enrollment; each later
   step's wait counts from the previous send. `SequenceDispatchJob` runs every
   minute and hands due enrollments to `SequenceStepSendJob`.
3. **Before every step** the subscriber is checked: unsubscribed → exits
   (`unsubscribed`); on the suppression list → `suppressed`; in the exit
   segment → exits (`exit_segment`); in the step's skip segment → the step is
   skipped (counted) and the next one is scheduled.
4. **Finish.** After the last step the enrollment is `completed`. With a
   *wait after last step* it stays active that long first (so a goal or exit
   segment can still take it out), then gets the same unsubscribe and
   suppression checks as a step before it completes. *Tag on finish* tags
   everyone who completes.

The hourly sweep also exits active enrollments that have entered the exit
segment between sends.

Nobody enrolls who is unsubscribed, suppressed, already in the exit segment,
already active in the sequence, or has ever been enrolled in one of the
sequences listed under *Not if enrolled in*.

## Hours between marketing emails

A team can set a minimum number of hours between two marketing emails to one
subscriber (`teams.marketing_send_gap_hours`, blank = no minimum, the
default). Campaigns and sequences count together.

- **Sequence step inside the gap.** The step waits. Its `next_send_at` moves
  to the moment the gap ends (last marketing email + the gap) and
  `current_step` stays where it is, so the step is sent later, once, in order.
  The steps after it keep their waits, counted from when it actually goes
  out. A step action from the previous step keeps waiting for its click or
  goal meanwhile.
- **Campaign inside the gap.** The subscriber is skipped. They get a Delivery
  with status `skipped`, counted in `campaign.stats["gap_skipped"]`, the
  postmortem's `skipped` and the campaign page. A resume doesn't mail them.
- **Transactional sequences** (a login link, a receipt) are always sent right
  away and don't count toward the gap. Tick *Transactional* on the sequence,
  or `sequences_update` with `transactional: true`.

The clock is `subscribers.last_marketing_sent_at`, stamped when a campaign or
non-transactional sequence email is sent (test sends don't count). It is
stamped even with no gap set, so turning the gap on later is measured from
real history. Set it from the team's settings page, the teams API
(`marketing_send_gap_hours`), Avo, or MCP `team_update_settings`.

## Send window

A team can limit when sequence steps go out (off by default). Settings on the
team: `send_window_enabled`, `send_window_days` (0 = Sunday .. 6 = Saturday,
default Monday to Friday), `send_window_start_hour` (default 8),
`send_window_end_hour` (default 18, exclusive) and `send_window_time_zone`.
Set them through the teams API, Avo, or MCP `team_update_settings`;
`team_get_current` reads them.

- **Time zone.** The recipient's: a subscriber custom attribute named
  `timezone` or `time_zone` holding a valid zone. Otherwise the team's
  `send_window_time_zone`, then the team's own time zone, then UTC.
- **When due times are set,** a step that would land outside the window is
  pushed to the next allowed slot (for example Monday 08:00 local).
- **At send time** the step is checked again. Outside the window it goes back
  to wait for the next slot without sending, so steps already due over a
  weekend hold. `current_step` stays put and later steps keep their delays,
  counted from when this one goes out.
- **Transactional sequences** ignore the window. Campaigns aren't affected.

## Goals, tags and step actions

- **Tags** live on the subscriber (`subscribers.tags`), separate from
  `custom_attributes`, so the app sync doesn't wipe them. Segment rules can
  filter on them (*Tags contains …*), which makes them usable in trigger,
  exit, skip and goal segments.
- **Goal.** A sequence goal is a segment, an event name, or both. It is "hit"
  when the subscriber is in the goal segment or tracks the goal event after
  the step was sent.
- **Tag when sent** tags the subscriber as each step sends.
- **Step action.** *On goal hit* or *on link clicked* (a human click on a link
  in that step's email), add a tag, exit the sequence, or both. The action is
  checked hourly and once more just before the next step sends; after the
  last step it is checked only during the *wait after last step*.

This is how Intercom Series branches flatten: "if goal → tag and exit" is a
step action, "send only if not X" is a skip segment, and "no goal by the end →
tag" is a finish wait plus tag on finish.

## Relative dates in segments

*Within the last N days* and *more than N days ago* are evaluated when the
segment runs, not when it's saved. Epoch-second attributes whose key ends in
`_at` (for example `last_active_at`) get the same day-window operators.

## Importing Intercom Series

`bin/rails sequences:import_intercom_series TEAM_ID=… EXPORT_DIR=… SPEC=spec.yml
SENDER_ADDRESS_ID=… EMAIL_TEMPLATE_ID=…` reads a Series export (one JSON per
series) and a YAML spec that says how each series flattens (segments to create,
trigger, exclusions, goal, steps with their ruleset ids, waits, skip segments,
tags and actions). Email bodies convert to Markdown inside the given template
(required: without one the steps would be plain text and the Markdown would show
raw). Intercom merge tags (`{{custom_data.x|fallback:"y"}}`, URL-encoded tags)
are kept as written; the renderer understands them. Sequences
are created as drafts; nothing sends until someone activates them. Rerunning
skips series that already exist. `DRY_RUN=1` reports without writing. See
`Sequences::IntercomSeriesImporter`.

The MCP tool `sequences_import_intercom` runs the same import for the token's
team, one series per call: `series_json` (the export), `spec` (the whole spec or
that series' entry, plus `segments` for an entry), `email_template_id`,
`sender_address_id`, and `dry_run` (default true). Exclusions resolve against
sequences already on the team, so import excluded series first.

## Re-entry

- Blank re-entry days: once per subscriber, ever.
- `N` days: may enroll again once the previous enrollment started at least
  `N` days ago (and isn't still active).

## Sending

Each step owns a hidden backing campaign (status `sequence`, not listed with
regular campaigns) and sends through the same SES path as campaigns. Opens,
clicks, bounces, complaints and unsubscribe links all work as they do for
campaigns, and every `Delivery` carries `sequence_step_id`. An email SES
refuses is retried hourly up to 3 times, then the enrollment exits with
`send_failed`. When SES turns the whole account away (too fast, daily limit, no
connection), people wait and it's tried every hour without using up an attempt.
When SES doesn't answer at all, the person may have the email, so it isn't sent
again and they move on to the next step.

A marketing step needs an unsubscribe link and a postal address (see
[setup-ses.md](setup-ses.md#what-every-marketing-email-must-have)). Activating
a sequence checks every step. If a step loses them later, or the team has no
SES, people wait on that step and it's tried again every hour, without using up
the 3 attempts. The step before keeps waiting for its click or goal. The
sequence page and `sequences_list` (`sending_blocked_reason`)
say why. Sequences marked transactional are exempt from the link and address.

Pausing a sequence holds enrollments where they are; activating it again
resumes them. A sequence needs a sender address and at least one step to
activate.

Removing a step moves anyone waiting on it to the next step.

## Stats

The sequence page answers five questions, all computed by
`Sequences::Analytics` (the index uses the lighter `Sequences::IndexSummary`):

| Question | Where |
|---|---|
| Is it working? | Summary strip: goal rate (or completion rate if no step exits on goal), enrolled, click rate, median time to goal |
| Where do people drop out? | "The path": per step, reached, continued from the previous step, share of entrants, clicks, opens, bounces, unsubscribes; the step with the lowest continue rate is flagged |
| How do people leave? | "How people left": goal, completed, unsubscribed, exit rule, suppressed or send failed, still in progress. Every enrollment counted once |
| Is it getting better? | Goal (or completion) rate by the week people enrolled, last 26 weeks |
| How long to goal? | Distribution, median and 90th percentile of enrollment to goal |

Things to know when reading the numbers:

- **Goal rate is correlation.** There is no holdout group, so some of the
  people who hit the goal would have converted anyway.
- **Goal hits are only recorded on steps whose action exits people on goal.**
  A goal reached by anyone else leaves no trace. A sequence with a goal but no
  such step falls back to the completion rate. So does one whose only goal
  exit is on the last step with no finish wait: that action can never fire,
  because the enrollment completes right after the email goes out.
- **Automated opens (Apple Mail Privacy Protection, link scanners) are
  excluded from opens;** a human link click counts as an open. Same
  definition as `Campaign#delivery_stats`.
- **Reached** is sent plus skipped by the step's skip rule. **Continued** is
  measured among people whose wait is over, so a burst of new enrollments is
  not read as drop-off. People who hit the goal are left out of it and of the
  lowest-continue-rate flag; the gap shows them on their own line ("N hit the
  goal").
- A cohort bar is an outline until its last member has had the sequence's
  total delay plus the finish wait to finish. Weeks under 5 people draw a dot.
- A bounced person stays enrolled unless the address is then suppressed.
- Step counts can drift apart, for two reasons. The send job keeps an email
  that went out even if the enrollment ended meanwhile (an unsubscribe during
  the send), so that person counts as reaching the step and as leaving before
  it. And deleting a step re-points only active enrollments, so people who had
  already exited or been suppressed keep the old step number (issue #178 tracks
  the data fix; the page only reports it). The path shows a note when the
  difference passes 1 person and 2% of those enrolled.

`Sequence#step_stats` and `#enrollment_counts` remain for `sequences_stats`
and `sequences_list` over MCP. They agree with the page wherever they
overlap (see `test/controllers/account/sequences_legacy_numbers_test.rb`).
To look at the pages with prod-shaped data in development, run
`bin/rails sequences:demo_seed` (refuses to run in production).
