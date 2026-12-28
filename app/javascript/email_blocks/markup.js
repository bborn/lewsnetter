// Text helpers with no DOM, so the same code runs in the browser and in tests.
export const esc = (s) => String(s ?? "").replace(/&(?!(?:#\d+|\w+);)/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;")
export const token = (c) => String(c).replace("#", "x")

const ALLOWED = new Set(["p", "br", "strong", "em", "u", "a", "ul", "ol", "li"])
const SAFE_URL = /^(https?:|mailto:|tel:|sms:|#|\{\{)/i

// Allow-list for text: formatting tags only, and `href` as the only attribute.
// Every other < or > is text, so a tag left open cannot swallow what follows.
export function clean(html) {
  return String(html ?? "")
    .replace(/<(script|style)\b[\s\S]*?<\/\1\s*>/gi, "")
    .replace(/<!--[\s\S]*?-->/g, "")
    .split(/(<\/?[a-z][a-z0-9]*\b(?:[^<>"']|"[^"]*"|'[^']*')*>)/i)
    .map((part, i) => i % 2 ? cleanTag(part) : part.replace(/</g, "&lt;").replace(/>/g, "&gt;")).join("")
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

export const inlineText = (html, c) => styleLinks(clean(html).replace(/<\/?(p|ul|ol|li)>/g, ""), c)

export const plain = (html) => String(html ?? "").replace(/<br\s*\/?>|<\/p>|<\/li>/gi, " ").replace(/<[^>]*>/g, "")
  .replace(/&nbsp;/g, " ").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/\s+/g, " ").trim()

// {{ first_name | default: "there" }}
export const TAG = /\{\{\s*([\w.]+)\s*(?:\|\s*default:\s*(?:"|&quot;)(.*?)(?:"|&quot;)\s*)?\}\}/g
export const tag = (name, fallback) => fallback ? `{{ ${name} | default: "${fallback.replace(/"/g, "'")}" }}` : `{{ ${name} }}`
// Fills tags with one person's details. `wrap` decorates values in the text but
// never inside an attribute such as href.
export const fillTags = (html, person, wrap = (v) => v) => html.split(/(<[^>]*>)/).map((part) =>
  part.replace(TAG, (all, name, fallback) => {
    if (name === "unsubscribe_url") return "#unsubscribe"
    const value = esc(person?.[name] || fallback || "")
    return part[0] === "<" ? value : wrap(value, name, !person?.[name])
  })).join("")
