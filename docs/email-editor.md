# The email editor

A page for making an email out of blocks: headings, text, pictures, buttons,
products and columns. An agent works beside it when the app has an AI key. How a
team's emails look comes from its brand (Brand in the menu). Markdown campaigns
keep their own form.

Every team has it. "New email" on the campaigns page starts one, and "Write in
Markdown" beside it opens the other form.

## Turning it off

For one team: in Avo (Teams → edit) take the tick out of `email_builder_enabled`,
or in the console:

    Team.find(id).update!(email_builder_enabled: false)

The switch is about new emails:

- "New email" goes away, and agents can't start one (`emails_create`).
- The emails a team made in the editor stay. They can be opened, changed and
  sent, and keep their agent and the team's brand.
- Scheduled emails go out as planned.
