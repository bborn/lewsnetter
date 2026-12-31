// The email the kit is shown on. It has everything a kit changes.
import {make} from "../email_blocks/registry.js"

export const SAMPLE = {
  v: 1, meta: {subject: "Sample"},
  blocks: [
    make("logo"),
    make("heading", {text: "Heading", level: 1}),
    make("text", {text: "<p>Body text with <a href=\"https://example.com\">a link</a>. The studio is open Tuesday to Saturday, 10 to 5.</p>"}),
    make("button", {text: "Read more", href: "https://example.com"}, {padBottom: 32}),
    make("heading", {text: "Accent color", level: 2}, {bg: "accent", padTop: 32}),
    make("text", {text: "<p>Highlighted text</p>"}, {bg: "accent", padBottom: 28}),
    make("heading", {text: "Primary color", level: 3}, {bg: "primary", padTop: 28}),
    make("button", {text: "Save a spot", href: "https://example.com"}, {bg: "primary", padBottom: 32}),
    make("footer", {reason: "You signed up for our emails."})
  ]
}
