// The email the kit is shown on. It has everything a kit changes.
import {make} from "../email_blocks/registry.js"

export const SAMPLE = {
  v: 1, meta: {subject: "Sample"},
  blocks: [
    make("logo"),
    make("heading", {text: "A heading in your brand", level: 1}),
    make("text", {text: "<p>This is how your words look, with <a href=\"https://example.com\">a link</a> in them. Every new email starts like this.</p>"}),
    make("button", {text: "Read more", href: "https://example.com"}, {padBottom: 32}),
    make("heading", {text: "On your accent color", level: 2}, {bg: "accent", padTop: 32}),
    make("text", {text: "<p>Good for one thing people should notice.</p>"}, {bg: "accent", padBottom: 28}),
    make("heading", {text: "On your main color", level: 3}, {bg: "primary", padTop: 28}),
    make("button", {text: "Save a spot", href: "https://example.com"}, {bg: "primary", padBottom: 32}),
    make("footer", {reason: "You signed up for our emails."})
  ]
}
