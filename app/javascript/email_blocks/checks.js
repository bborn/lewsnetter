// The checks run on every change in the editor and again before a send.
// "stop" blocks a send (CampaignSendCheck in Rails). "fix" is worth a look.
// Rails judges `legal` ones on the finished email instead, by its own rules.
import {brandFor, resolve, onPhones, BIGGEST_ON_PHONES, behind, roomFor, CLIP, bytes} from "./compile.js"
import {contrast, isDark, roleHex, similarFont, textOn, quietOn, buttonOn} from "./brand.js"
import {walk} from "./document.js"
import {BLOCKS} from "./registry.js"
import {clean, plain, TAG} from "./markup.js"

// The first word that is wider than its place. An estimate: letters differ, and
// so do the fonts people have. A detail filled in for each reader isn't counted.
function tooLong(b, brand, size, width) {
  const mono = b.type === "coupon" || similarFont(brand.fonts.heading) === "Courier New", gap = b.type === "coupon" ? 2 : 0
  const wide = (letter) => mono ? 0.6 : /[A-Z@%&mwMW]/.test(letter) ? 0.72 : /[iljtfrI.,:;'’!|()\-]/.test(letter) ? 0.32 : 0.54
  const words = plain((b.props.text || "").replace(/\{\{[\s\S]*?\}\}|\{%[\s\S]*?%\}/g, " ")).split(" ")
  return words.find((word) => [...word].reduce((sum, letter) => sum + wide(letter) * size + gap, 0) > width)
}

export function check(doc, baseBrand, html = "") {
  const brand = brandFor(baseBrand, doc), out = []
  const add = (level, id, title, detail, more) => out.push({level, id, title, detail, ...more})
  let footer = false, bg = "paper", row = "paper"

  for (const {block: b, parent} of walk(doc.blocks)) {
    const s = resolve(b, brand), phone = onPhones(b, brand)
    if (!parent) bg = row = s.bg && s.bg !== "none" ? s.bg : "paper"
    else bg = behind(resolve(parent.block, brand), parent.column, row)
    if (b.type === "heading" && (phone.size || s.size) > BIGGEST_ON_PHONES && !phone.hidden) add("fix", b.id, "This heading is too big for a phone", "Switch to Phone and give it a smaller size there, up to 48.")
    if (["heading", "coupon"].includes(b.type)) {
      const room = roomFor(parent, brand), frame = b.type === "coupon" ? 60 : 0
      const [there, word] = [["", s.size, room.computer], [" on phones", phone.size || s.size, room.phone]]
        .map(([where, size, width]) => [where, tooLong(b, brand, size, width - frame)]).find(([, long]) => long) || []
      if (word) add("fix", b.id, `“${word}” is too wide${there}`, "It breaks in the middle. Make it smaller, or give it more room.")
    }
    if (b.type === "footer") footer = true
    if (b.type === "image") {
      if (!b.props.src) add("stop", b.id, "Image block is empty", "Pick an image or delete the block.")
      else if (!b.props.alt?.trim()) add("fix", b.id, "Image has no alt text", "Say what is in the picture for people who cannot see it.")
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
    const empty = b.props.text !== undefined && !plain(b.props.text)
    if (empty && b.type === "coupon") add("stop", b.id, "The coupon has no code", "Type your code, or delete the block.")
    else if (empty) add("fix", b.id, "Empty text", "Write something or delete the block.")
    if (b.type === "coupon" && b.props.text.trim().toUpperCase() === BLOCKS.coupon.defaults.props.text) add("stop", b.id, "The coupon still has the sample code", "Type your own code, or delete the block.")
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
  if (["heading", "text", "quote", "coupon"].includes(b.type)) return [text(s.color || textOn(brand, bg)), fill(bg), s.size]
  if (b.type === "button") {
    const {fill: f, label} = buttonOn(brand, bg, s)
    return [text(label), fill(s.variant === "outline" ? bg : f), s.size]
  }
  return null
}
