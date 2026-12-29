// The checks run on every change in the editor and again before a send.
// "stop" blocks a send (CampaignSendCheck in Rails). "fix" is worth a look.
// Rails judges `legal` ones on the finished email instead, by its own rules.
import {brandFor, resolve, CLIP, bytes} from "./compile.js"
import {contrast, isDark, roleHex, textOn, quietOn, buttonOn} from "./brand.js"
import {walk} from "./document.js"
import {clean, plain, TAG} from "./markup.js"

// Why someone's yes to a picture doesn't count in an email.
export const heldFor = (name) => `The email gives ${name ? `“${name}”` : "a merge tag in the address"} another value with an assign, capture or for tag, so the address isn’t the one that was agreed to.`

// `waiting` are addresses of pictures a person has not said yes to yet, `held`
// those with a name in them that this email gives another value.
export function check(doc, baseBrand, html = "", {waiting = [], held = {}} = {}) {
  const brand = brandFor(baseBrand, doc), out = []
  const add = (level, id, title, detail, more) => out.push({level, id, title, detail, ...more})
  let footer = false, bg = "paper"

  for (const {block: b, parent} of walk(doc.blocks)) {
    const s = resolve(b, brand)
    if (!parent) bg = s.bg && s.bg !== "none" ? s.bg : "paper"
    if (b.type === "footer") footer = true
    if (b.type === "image") {
      if (!b.props.src) add("stop", b.id, "Image block is empty", "Pick an image or delete the block.")
      else if (Object.hasOwn(held, b.props.src)) add("stop", b.id, "A picture’s address changes in this email", `${heldFor(held[b.props.src])} Take that out, or use another picture: ${b.props.src}`)
      else if (waiting.includes(b.props.src)) add("stop", b.id, "A picture is waiting for a person", `Look at the address, then choose Use it or Remove in the editor: ${b.props.src}`)
      if (b.props.src && !b.props.alt?.trim()) add("fix", b.id, "Image has no alt text", "Say what is in the picture for people who cannot see it.")
    }
    if (b.type === "logo") {
      if (b.props.show === "name" || !brand.logo) { if (!brand.name?.trim()) add("fix", b.id, "Your logo block is empty", "Add your name or a logo to your brand.") }
      // Without a version for dark backgrounds the same picture shows on all of them.
      else for (const dark of [false, true]) {
        const deep = isDark(roleHex(brand, bg, {dark, fill: true})), tone = deep && brand.logo.dark ? null : brand.logo.tone
        if (tone === (deep ? "dark" : "light")) { add("fix", b.id, `Your logo is hard to see${dark ? " in dark mode" : ""}`, deep ? "Add one for dark backgrounds to your brand." : "It is a light picture on a light background."); break }
      }
    }
    if (b.columns?.some((c) => !c.length)) add("fix", b.id, "A column is empty", "It leaves a hole. Fill it, or use fewer columns.")
    const nowhere = (url) => !url || /^(https?:\/\/|mailto:|tel:|sms:)$/i.test(url)
    if (b.type === "button" && nowhere(b.props.href)) add("stop", b.id, `“${b.props.text}” goes nowhere`, "Add a link to the button.")
    if (b.props.text !== undefined && !plain(b.props.text)) add("fix", b.id, "Empty text", "Write something or delete the block.")
    for (const [label, url] of b.props.links || []) if (nowhere(url)) add("stop", b.id, `“${label}” goes nowhere`, "Add an address to the link.")
    if (b.type === "social" && !b.props.links?.length) add("fix", b.id, "No social links yet", "Add one or delete the block.")
    if (/<a href="(#|)"/.test(clean(b.props.text))) add("stop", b.id, "A link in the text goes nowhere", "Add an address to it.")

    for (const [, name, fallback] of (b.props.text || "").matchAll(TAG))
      if (!fallback && name !== "unsubscribe_url") add("fix", b.id, `${name.replace(/_/g, " ")} has no fallback`, "People without one on file will see a gap.")

    // Contrast is measured in light and in dark. The footer holds the way out,
    // so one nobody can see stops the send.
    if (b.type === "footer") {
      const [ratio, dark] = [false, true].map((d) => [contrast(roleHex(brand, quietOn(brand, bg), {dark: d}), roleHex(brand, bg, {dark: d, fill: true})), d]).sort((x, y) => x[0] - y[0])[0]
      if (ratio < 4.5) add(ratio < 3 ? "stop" : "fix", b.id, `The footer is hard to read${dark ? " in dark mode" : ""}`, `Contrast is ${ratio.toFixed(1)} to 1. It needs 4.5. Change the quiet text color or the footer's background.`)
    }
    for (const dark of [false, true]) {
      const pick = pairFor(b, s, brand, dark, bg)
      if (!pick) continue
      const [fg, back, size] = pick, ratio = contrast(fg, back), need = size >= 24 ? 3 : 4.5
      if (ratio < need) { add("fix", b.id, `Hard to read${dark ? " in dark mode" : ""}`, `Contrast is ${ratio.toFixed(1)} to 1. It needs ${need}.`); break }
    }
  }
  if (!footer) add("stop", null, "No unsubscribe link", "Add a Footer block. The law asks for a way out and a postal address.", {legal: true})
  else if (!brand.address?.trim()) add("stop", null, "No postal address", "Save yours under Email Sending.", {legal: true})
  if (!doc.meta.subject?.trim()) add("stop", null, "No subject", "Write one at the top of the email.")
  const size = bytes(html)
  if (size > CLIP) add("stop", null, "Gmail will cut this email short", `It is ${Math.round(size / 1024)} KB. Gmail cuts at about 102 KB.`)
  else if (size > CLIP * 0.8) add("fix", null, "Close to Gmail's limit", `It is ${Math.round(size / 1024)} KB of about 102 KB.`)
  return out.sort((a, b) => (a.level === "stop" ? 0 : 1) - (b.level === "stop" ? 0 : 1))
}

function pairFor(b, s, brand, dark, bg) {
  const text = (c) => roleHex(brand, c, {dark}), fill = (c) => roleHex(brand, c, {dark, fill: true})
  if (["heading", "text", "quote"].includes(b.type)) return [text(s.color || textOn(brand, bg)), fill(bg), s.size]
  if (b.type === "button") {
    const {fill: f, label} = buttonOn(brand, bg, s)
    return [text(label), fill(s.variant === "outline" ? bg : f), s.size]
  }
  return null
}
