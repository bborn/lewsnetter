# The email editor

A page for making an email out of blocks: headings, text, pictures, buttons,
products and columns. An agent works beside it when the app has an AI key. How a
team's emails look comes from its brand (Brand in the menu). Markdown campaigns
keep their own form.

It is off until you turn it on for a team, with `email_builder_enabled` (Avo:
Teams → edit, or `Team.find(id).update!(email_builder_enabled: true)`). For every
team there is now, in the console:

    Team.update_all(email_builder_enabled: true)

## Turning it off

Take the tick out again, or use `false` above. The switch is about new emails:

- "New email" goes away, and agents can't start one (`emails_create`).
- The emails a team made in the editor stay. They can be opened, changed and
  sent, and keep their agent and the team's brand.
- Scheduled emails go out as planned.
