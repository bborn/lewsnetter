# Sign-up forms

A form is a page where people add themselves to a team's list. They get one
email asking them to confirm, and are added when they press its button. Whoever
manages the team can turn that email off, see
[Without a confirmation email](#without-a-confirmation-email).

Every team has them. To turn them off for one, take the tick out of
`signup_forms_enabled` (Avo: Teams → edit, or
`Team.find(id).update!(signup_forms_enabled: false)`). Its pages then answer 404,
its public forms too.

To stop every form of every team at once, without a deploy, run this in the
console. All pages answer 404, and no confirmation email goes out, not even for
sign-ups that are waiting for theirs. Those stay blocked, so people have to sign
up again later.

    Team.update_all(signup_forms_enabled: false)

A form can be made and changed at any time. To publish it, a team needs Amazon
SES out of its sandbox and a verified sender. While `ALLOWED_HOSTS` is set and
`CUSTOMER_DOMAIN` isn't, it also needs a link host of its own, so that no
customer's page is on the host where people sign in. A form whose team removes
its link host closes, with that as its reason. The setup page lists what is
missing, with a link to where it's done.

People who manage the team set forms up under Audience → Sign-up forms, or with
the `signup_forms_*` tools. The preview there draws the real pages and email
(`Signups::Preview`).

A form can start one sequence, with the trigger "Signs up with a form", when
somebody confirms. The sequence's own rules decide who gets it: once each unless
it allows more, nobody in its exit segment. While it isn't on, people can still
sign up, but it isn't started for them, not later either. The setup page says so,
and the form can't be published until it's on or taken off the form.

A form only adds people. It can't send a campaign. The confirmation email's
subject, message and button can't hold a web address, because it goes to any
address people type. The same goes for what stands around them: the team's name
(or its brand kit's), its postal address, the sender's name, and the part before
the @ in the sender's and reply-to addresses. A name may be the team's own
domain ("Shop.example"), when that is a domain verified in Amazon SES or the
team's link host. They're checked when the form is
published and again before every email. If one has a web address in it, nothing
goes out, the sign-up is tried again every hour for a day, and the admins are
told what to fix.

## Addresses

| | |
|---|---|
| `GET /f/:slug` | The form |
| `POST /f/:slug` | Saves the sign-up, starts `SignupJob`, goes to `/sent` |
| `GET /f/:slug/logo` | The brand kit's logo |
| `GET /f/:slug/seen.gif` | The picture that counts views in pasted code |
| `GET /f/:slug/sent` | "Check your email" |
| `GET /f/:slug/welcome` | "Thanks for signing up", or on to the owner's own page |
| `GET /f/:slug/check` | On to `/check/:token` at the app's own address |
| `GET /check/:token` | Checks for bots, on the app's own address only |
| `POST /check/:token` | Adds the person, or shows a button that sends the confirmation email |
| `GET /confirm/:token` | Asks "add this address?" |
| `POST /confirm/:token` | Adds the person |
| `GET /confirm/:token/stop` | Asks "didn't ask for this?" |
| `POST /confirm/:token/stop` | Puts the address on the team's suppression list, and unsubscribes it |

They're served on the team's link host: its own, its name under
`CUSTOMER_DOMAIN`, or the app's host if there is neither. A link
host has only the forms of the team that owns it. No page sets a cookie, and only
the check for bots runs a script. A slug is never used for a second form.

The pages have the look of the team's brand kit: its name, logo, colors, fonts
and buttons. Only checked values get in (`Signups::Look`), and a color that
couldn't be read is replaced by another of the kit's. The logo is served from
the form's own address (`GET /f/:slug/logo`), because the pages load nothing from
elsewhere. One that wasn't uploaded in Lewsnetter, or can't be seen on the
kit's background, is left out and the name is there instead.

## On the team's own site

The setup page has code to paste (`Signups::Embed`), and `signup_forms_get` returns
it as `embed_code`. **Card** has the brand kit's look written into every tag.
**Plain** takes the site's fonts and boxes. It is a plain HTML form that posts to
the form's address and opens our page in a new tab, where the visitor reads
"Check your email" or what is missing.

Site builders change what people paste, so the code has no script, no `<style>`,
no ids and no `{ }`. All it loads is a picture of one pixel that counts views.
The form works without it, so whoever doesn't want it can delete that line. Required questions are required without
scripts. A browser can't check "choose at least one" by itself, so our page
asks for that.

| Site | Where | Good to know |
|---|---|---|
| Plain HTML | Anywhere in the page | A `form-action` policy on the site has to allow the form's address |
| Squarespace | Code block, set to HTML | |
| WordPress | Custom HTML block | WordPress takes forms out for people who may not post unfiltered HTML, and on the free WordPress.com plan. Link to the page instead |
| Shopify | Custom Liquid section or block | |
| Wix | Embed Code → Embed HTML | Shown in a frame, so the box has to be high enough |
| Webflow | Code Embed element | Up to 50,000 characters. Not inside a Webflow form |

Code that was pasted before a change keeps working. It carries a signed note with the
words that were on it, and those are saved with the sign-up as what the person
agreed to. New questions and words show up once the code is pasted again. If the
team changes its link host, the code has to be pasted again too.

The page has a stamp that turns away a form sent within 2 seconds. Pasted code
is the same for every visitor and can't have one. The hidden field, the limits
below and the confirmation email work the same for both.

## One answer for every address

`POST /f/:slug` never looks the address up, so the answer can't show who is on
a list. It checks how the address is written, saves a row in `signups` and
starts a job. The job decides:

| The address is | What happens |
|---|---|
| New, already waiting, or subscribed | Confirmation email |
| Unsubscribed | Confirmation email. Pressing the button subscribes them again |
| Marked an email as spam | Nothing, ever |
| Bounced, blocked by the owner, erased on request, or said "I didn't ask for this" | Nothing, until the owner removes the suppression |
| Suppressed after repeated soft bounces | One confirmation email. Pressing the button lifts the suppression |

Someone who is on the list already gets the form's tags and any details they
hadn't given. Nothing the team knows is replaced.

## Without a confirmation email

`confirmation_required` can be turned off for a form on its setup page, after a
warning. No tool and no other setting can do that.

Then somebody new is added right away, once a check for bots is passed:

1. `POST /f/:slug` saves the sign-up and goes to the check. That page is on the
   app's own address, because a Turnstile key only works on hosts listed with
   Cloudflare, and customers' hosts allow no scripts. It has the form's colors
   and nothing a customer wrote.
2. Cloudflare Turnstile answers without the visitor doing anything. The server
   asks Cloudflare whether that is true, and whether the answer was made on our
   host for this very sign-up (`Signups::BotCheck`).
3. `SignupJob` adds them and starts the form's sequence, and the visitor is back on
   the form's host, at "Thanks for signing up" or the owner's page.

Any doubt leads to the ordinary confirmation email, never to adding somebody:

- Cloudflare says no or can't be reached, or there are no scripts: the page has a
  button that sends the email.
- Somebody closes the page: they get the email after 10 minutes.
- One of the limits for adding people is reached.

| The address is | What happens |
|---|---|
| New | Added |
| Unsubscribed, and nothing else | Confirmation email. Pressing the button subscribes them again |
| Subscribed | Nothing. No tags, no answers, no sequence |
| Bounced, reported as spam, or on the suppression list | Nothing |

The page says the same in every case: "Thanks for signing up", and a line that people who have been
on the list before should check their email.

| Limit for adding people | |
|---|---|
| A new team: under 7 days old, or none of its emails has arrived yet | 30 a day over all its forms |
| One mailbox | Once per team, 3 a day across the app |
| One domain | 20 an hour per team, 100 for big mail services like Gmail |

The first email they get after that, whatever it is, ends with "You get this because your
address was typed into a sign-up form" and the link "I didn't ask for this". A
bounce or spam report about it counts for the form. With 2 reports or 6 bounces in the
form's last 100 emails, the confirmation turns itself back on, the admins are told, and
the log has `[forms] … reason=confirmation_on_for_complaints` (or `_bounces`). The form
stays open. The confirmation can't be turned off while the last 100 emails are over that,
also not by closing the form and publishing it again.

The two keys are in [self-hosting.md](self-hosting.md#sign-up-forms-without-a-confirmation-email).
Without them people are added unchecked, `signups.checked_at` stays empty, and the setup
page warns about it. The limits above still count. Where the app takes payments, it adds nobody
unchecked: the switch isn't there, and forms that have it off send the email.

## Records

Each row in `signups` is also the record of what somebody agreed to: the wording
they read, the time, the site the form was on, their IP address and browser, and when and
from which address they confirmed. A subscriber's page shows it ("Signed up with a form"),
with the IP address only for people who may change subscribers.

"Download CSV" on the form's setup page (`Signups::Download`) has everybody the
form put on the list. It is for admins, like the file with all subscribers. Somebody who hasn't
confirmed isn't in it, so that nobody imports them as subscribers. No tool returns
any of this.

## Questions

Up to 10, in the owner's order, in `signup_forms.extra_fields`. The rules are in
`SignupForm::Question`. An answer becomes the custom attribute `key`. The segment
builder offers the question and its choices before anybody has answered.

| Kind | Saved as | Rules |
|---|---|---|
| `short_text` | Text | 100 characters, no web addresses |
| `long_text` | Text | 1,000 characters, no web addresses |
| `choose_one` | Text | One of the form's choices |
| `choose_several` | A list | Only the form's choices, at least one if it's required |
| `checkbox` | true or false | Must be ticked if it's required |

Whoever fills in the form chooses the answers. Don't give a question a key that
decides who gets what, like `plan` or `vip`: a visitor could put themselves in
that segment. An answer only fills an attribute that is empty, and never
replaces what the team knows.

The first name can be required too. The server checks all of this. A page or a
pasted form that doesn't send a question at all leaves the attribute alone.

## Numbers

The list and `signup_forms_stats` show the last 30 days (`Signups::Numbers`):
views, sign-ups, confirmed, and how many of the ones before that is.

- **Views** are page loads, on the form's page and wherever its code is. They're
  kept as one number per form and day (`signup_form_days`), with no cookie and
  nothing about who looked. Known robots and pages a browser loads ahead aren't
  counted, and one visitor counts at most 20 times a day per form. For that the
  address is scrambled with the app's secret and forgotten after a day. Code that
  was pasted without the picture counts no views.
- **Sign-ups** count each address once per form, and leave out blocked ones.
  Without a rate, there were fewer views than sign-ups.
- Not longer than 30 days, because sign-ups nobody confirms are deleted then.

## Limits

| What | Limit |
|---|---|
| A visitor (IPv4 address or IPv6 /64) | 20 tries per form in 10 minutes, 150 tries a day over all forms |
| An address | 1 email in 10 minutes and 3 a day per team, 10 a day across the app. `sam+1@` counts as `sam@` |
| A form | 200 sign-ups an hour. `teams.signups_per_form_hour` changes it |
| A team | 1,000 sign-ups a day. `teams.signups_per_day` changes it |
| Bounces | The form closes when more than 5 of its last 100 confirmation emails bounce |
| Spam reports | The form closes when 2 of its last 100 confirmation emails are reported |
| "I didn't ask for this" | The form stays open. Admins are told when 10 of its last 100 confirmation emails get this answer |

The two limits for a form and a team are numbers on the team, empty for the
usual ones. Raise or lower them in Avo (Teams → edit) or with
`Team.find(id).update!(signups_per_form_hour: 50, signups_per_day: 200)`.

When a form closes itself, or a form or team reaches its limit, the log has one
line: `[forms] team=1 form=2 reason=closed_for_bounces` (or
`closed_for_complaints`, `closed_for_no_link_host`, `form_limit_an_hour`, `team_limit_a_day`; the limits at
most once an hour for each form).

Admins get an email when a form closes itself, and at most once a day when a
form or team is at its limit, when a form can't send its confirmation email, and
when many people say they didn't ask for it.

`SignupUpkeepJob` runs every five minutes. It tries again what Amazon SES
couldn't take, gives up after a day, and deletes sign-ups nobody confirmed
within 30 days. Deleting a subscriber deletes their sign-ups too.
