// What to say in an empty conversation: three things worth asking about this
// email, from its words and its checks. No model is asked.
import {walk} from "../email_blocks/document.js"
import {plain} from "../email_blocks/markup.js"

const words = (s) => s.split(/\s+/).filter(Boolean).length
const short = (s) => s.length > 34 ? `${s.slice(0, 32).trim()}…` : s
const STARTER = /^(Your headline|Say the main thing here)$/

// Each is {text}, ready to send, or {text, start} where `start` goes in the box
// for the person to finish.
export function ideas(doc, issues = []) {
  const blocks = [...walk(doc.blocks)].map(({block}) => block), has = (title) => issues.filter((i) => i.title.startsWith(title)).length
  const headings = blocks.filter((b) => b.type === "heading").map((b) => plain(b.props.text)), main = headings[0]
  const length = blocks.filter((b) => b.type === "text").reduce((n, b) => n + words(plain(b.props.text)), 0)
  if (!main || STARTER.test(main)) return [
    {text: "Write this email", start: "Write this email. It’s about "},
    {text: "Write an announcement", start: "Write an announcement. We’re launching "},
    {text: "Write an invitation", start: "Write an invitation to "}
  ]
  const alt = has("Image has no alt text"), gaps = issues.filter((i) => / has no fallback$/.test(i.title)).length, contrast = has("Hard to read")
  return [
    !doc.meta?.preheader?.trim() && {text: "Write the preview text"},
    alt && {text: alt === 1 ? "Describe the image without alt text" : `Describe the ${alt} images without alt text`},
    gaps && {text: "Add the missing fallbacks"},
    contrast && {text: "Fix low contrast"},
    length > 150 && {text: `Shorten the text (${length} words)`},
    words(main) > 8 && {text: `Shorten the heading “${short(main)}”`},
    {text: "Suggest three subject lines"},
    {text: `Make the opening warmer under “${short(main)}”`},
    !blocks.some((b) => b.type === "button") && {text: "Add a button"},
    {text: "Fix spelling and grammar"}
  ].filter(Boolean).slice(0, 3)
}
