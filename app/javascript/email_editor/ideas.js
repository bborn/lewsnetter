// What to say in an empty conversation: three things worth asking about this
// email, from its words and its checks. No model is asked.
import {walk} from "../email_blocks/document.js"
import {plain} from "../email_blocks/markup.js"

const words = (s) => s.split(/\s+/).filter(Boolean).length
const short = (s) => s.length > 34 ? `${s.slice(0, 32).trim()}…` : s
const STARTER = /^Say the main thing here$/

// Each is {text}, ready to send, or {text, start} where `start` goes in the box
// for the person to finish.
export function ideas(doc, issues = []) {
  const blocks = [...walk(doc.blocks)].map(({block}) => block), has = (title) => issues.filter((i) => i.title.startsWith(title)).length
  const headings = blocks.filter((b) => b.type === "heading").map((b) => plain(b.props.text)), main = headings[0]
  const length = blocks.filter((b) => b.type === "text").reduce((n, b) => n + words(plain(b.props.text)), 0)
  if (!main || STARTER.test(main)) return [
    {text: "Write this email with me", start: "Write this email. It’s about "},
    {text: "Announce something new", start: "Write an announcement. We’re launching "},
    {text: "Invite people to something", start: "Write an invitation to "}
  ]
  const alt = has("Image has no alt text"), gaps = issues.filter((i) => / has no fallback$/.test(i.title)).length, contrast = has("Hard to read")
  return [
    !doc.meta?.preheader?.trim() && {text: "Write the preview text"},
    alt && {text: alt === 1 ? "Describe the picture that has no alt text" : `Describe the ${alt} pictures without alt text`},
    gaps && {text: "Add a fallback where a detail can be missing"},
    contrast && {text: "Fix the colors that are hard to read"},
    length > 150 && {text: `Make it shorter. It’s ${length} words now`},
    words(main) > 8 && {text: `Shorten the heading “${short(main)}”`},
    {text: "Suggest three other subject lines"},
    {text: `Write a warmer opening under “${short(main)}”`},
    !blocks.some((b) => b.type === "button") && {text: "Add a button for the next step"},
    {text: "Check the wording and fix mistakes"}
  ].filter(Boolean).slice(0, 3)
}
