// Text helpers with no DOM, so the same code runs in the browser and in tests.
export const esc = (s) => String(s ?? "").replace(/&(?!(?:#\d+|\w+);)/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;")
export const token = (c) => String(c).replace("#", "x")

const ALLOWED = new Set(["p", "br", "strong", "em", "u", "a", "ul", "ol", "li"])
const SAFE_URL = /^(https?:|mailto:|tel:|sms:|#|\{[{%])/i

const text = (s) => s.replace(/</g, "&lt;").replace(/>/g, "&gt;")
const MAX_TAG = 4000

// Allow-list for text: formatting tags only, and `href` as the only attribute.
// Every other < or > is text, so a tag left open cannot swallow what follows.
// Merge tags pass through whole. One pass, so no input can make it slow.
export function clean(html) {
  const s = String(html ?? ""), lower = s.toLowerCase(), gone = new Set()
  // Where `mark` next ends. Once it isn't ahead it never will be.
  const past = (mark, from) => {
    if (gone.has(mark)) return -1
    const at = lower.indexOf(mark, from)
    if (at < 0) { gone.add(mark); return -1 }
    return at + mark.length
  }
  let out = "", start = 0, i = 0
  const keep = (end, add, next) => { out += text(s.slice(start, end)) + add; start = i = next }
  while (i < s.length) {
    const two = s.slice(i, i + 2)
    if (two === "{{" || two === "{%") { const end = past(two === "{{" ? "}}" : "%}", i + 2); i = end < 0 ? i + 2 : end; continue }
    if (s[i] !== "<") { i++; continue }
    const name = lower.slice(i, i + 12).match(/^<\/?([a-z][a-z0-9]*)/)?.[1]
    let end = -1
    if (lower.startsWith("<!--", i)) end = past("-->", i + 4)
    else if (name && (end = tagEnd(s, i)) > 0) {
      const body = s[i + 1] !== "/" && (name === "script" || name === "style") ? past(`</${name}`, end) : -1
      if (body > 0) end = past(">", body)
      if (end > 0) { keep(i, body > 0 ? "" : cleanTag(s.slice(i, end)), end); continue }
    }
    if (end > 0) keep(i, "", end); else i++
  }
  return out + text(s.slice(start))
}
// The end of the tag at `i`, or -1. Quoted values may hold < and >.
function tagEnd(s, i) {
  let quote = ""
  for (let j = i + 1; j < s.length && j < i + MAX_TAG; j++) {
    const c = s[j]
    if (quote) { if (c === quote) quote = "" }
    else if (c === ">") return j + 1
    else if (c === "<") return -1
    else if (c === '"' || c === "'") quote = c
  }
  return -1
}
function cleanTag(tag) {
  const raw = tag.match(/^<\/?([a-z][a-z0-9]*)/i)[1].toLowerCase(), name = {b: "strong", i: "em"}[raw] || raw
  if (!ALLOWED.has(name)) return ""
  if (tag[1] === "/") return `</${name}>`
  if (name !== "a") return `<${name}>`
  const [, , double, single] = tag.match(/\shref\s*=\s*("([^"]*)"|'([^']*)')/i) || [], href = (double ?? single ?? "").trim()
  return `<a href="${SAFE_URL.test(href) ? href.replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;") : "#"}">`
}

const styleLinks = (html, c) => html.replace(/<a href="([^"]*)">/g, (_, href) =>
  `<a href="${href}" class="k-${c.link}" style="color:${c.hex(c.link)};text-decoration:underline">`)

export function richText(html, c) {
  let out = clean(html)
  const last = out.lastIndexOf("<p>")
  out = out.replace(/<p>/g, (m, at) => `<p style="margin:0${at === last && out.trimEnd().endsWith("</p>") ? "" : " 0 1em"}">`)
    .replace(/<(ul|ol)>/g, '<$1 style="margin:0 0 1em;padding-left:1.3em">')
    .replace(/<li>/g, '<li style="margin:0 0 .35em">')
  return styleLinks(out, c)
}

// One line has no paragraphs or lists.
export const inlineMarkup = (html) => clean(html).replace(/<\/?(p|ul|ol|li)>/g, "")
export const inlineText = (html, c) => styleLinks(inlineMarkup(html), c)

export const plain = (html) => String(html ?? "").replace(/<br\s*\/?>|<\/p>|<\/li>/gi, " ").replace(/<[^<>]*>/g, "")
  .replace(/&nbsp;/g, " ").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/\s+/g, " ").trim()

// {{ first_name | default: "there" }}
export const TAG = /\{\{\s*([\w.]+)\s*(?:\|\s*default:\s*(?:"|&quot;)(.*?)(?:"|&quot;)\s*)?\}\}/g
export const tag = (name, fallback) => fallback ? `{{ ${name} | default: "${fallback.replace(/"/g, "'")}" }}` : `{{ ${name} }}`
// This person's value for a tag. A tag can be named after something every
// JavaScript object has, such as `constructor`, so only their own details count.
export const detail = (person, name) => (person && Object.hasOwn(person, name) && person[name]) || ""
// Fills tags with one person's details. `wrap` decorates values in the text but
// never inside an attribute such as href.
export const fillTags = (html, person, wrap = (v) => v) => html.split(/(<[^>]*>)/).map((part) =>
  part.replace(TAG, (all, name, fallback) => {
    if (name === "unsubscribe_url") return "#unsubscribe"
    const own = detail(person, name), value = esc(own || fallback || "")
    return part[0] === "<" ? value : wrap(value, name, !own)
  })).join("")
// The words someone reads, with tags filled in: for lists and labels.
export const reads = (html, person) => plain(fillTags(String(html ?? ""), person))
// What is left of a text without its merge tags, for rules about length. One
// pass, so no input can make it slow.
export function withoutTags(value) {
  const s = String(value ?? ""), found = {}
  // Where `mark` is next, at or after `from`. Remembered, so nothing is read twice.
  const next = (mark, from) => {
    if (!(found[mark] >= from)) { const at = s.indexOf(mark, from); found[mark] = at < 0 ? Infinity : at }
    return found[mark]
  }
  let out = "", kept = 0, i = 0
  for (;;) {
    const value = next("{{", i), logic = next("{%", i), at = Math.min(value, logic)
    if (at === Infinity) return out + s.slice(kept)
    const end = next(value < logic ? "}}" : "%}", at + 2)
    if (end === Infinity) i = at + 1
    else { out += s.slice(kept, at); kept = i = end + 2 }
  }
}

// Takes the em dashes out of words a model wrote. It likes them more than
// people do, and asking it not to isn't enough. Merge tags and tags, with the
// links in them, stay as they are.
export const undash = (text) => text.replace(/\{\{[^]*?\}\}|\{%[^]*?%\}|<[^>]*>|(?:[ \t\u00a0]*(?:—|&mdash;|&#8212;))+[ \t\u00a0]*/g, (found, at) => {
  if (found.startsWith("{") || found.startsWith("<")) return found
  const before = text.slice(0, at), after = text.slice(at + found.length)
  if (/(?:^|\n|<(?:p|li)(?:\s[^>]*)?>|<br\s*\/?>)(?:<[a-z][^>]*>)*$/i.test(before) || /^(?:<\/[a-z]+>)*(?:$|\n|<\/(?:p|li)>|<br\s*\/?>)/i.test(after)) return ""
  if (/\d$/.test(before) && /^\d/.test(after) && found.trim() === found) return "–"
  return /[.,:;!?]$/.test(before) || /^[.,:;!?]/.test(after) ? " ".repeat(/^[.,:;!?]/.test(after) ? 0 : 1) : ", "
})
