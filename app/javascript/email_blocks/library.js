// Starting an email from a template (lib/email_library): its drawings painted in
// the brand's colors, and words the brand would make hard to read put right.
import {validateTheme, merge, walk} from "./document.js"
import {kitFrom, toHtml} from "./compile.js"
import {check} from "./checks.js"
import {BLOCKS} from "./registry.js"

// Where a picture is while the email is still a template: this and its name.
export const PICTURES = "https://templates.invalid/"

// A drawing's colors, from a brand's. Sorted by lightness first, so a dark
// brand gets a night scene that reads, not a negative.
const rgb = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16))
const mix = (a, b, t) => "#" + rgb(a).map((v, i) => Math.round(v * (1 - t) + rgb(b)[i] * t).toString(16).padStart(2, "0")).join("")
const lum = (h) => { const v = rgb(h).map((x) => x / 255).map((x) => x <= .03928 ? x / 12.92 : ((x + .055) / 1.055) ** 2.4); return .2126 * v[0] + .7152 * v[1] + .0722 * v[2] }
const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + .05) / (y + .05) }
const hsl = (h) => { const [r, g, b] = rgb(h).map((v) => v / 255), M = Math.max(r, g, b), m = Math.min(r, g, b), l = (M + m) / 2, d = M - m; if (!d) return [0, 0, l]; return [(M === r ? ((g - b) / d + 6) % 6 : M === g ? (b - r) / d + 2 : (r - g) / d + 4) * 60, d / (1 - Math.abs(2 * l - 1)), l] }
const hex = (h, s, l) => "#" + [0, 8, 4].map((n) => { const k = (n + h / 30) % 12; return Math.round(255 * (l - s * Math.min(l, 1 - l) * Math.max(-1, Math.min(k - 3, 9 - k, 1)))).toString(16).padStart(2, "0") }).join("")
// The same hue, lighter. Mixing with white would turn hills and water gray.
const lift = (c, l, keep) => { const [h, s] = hsl(c); return hex(h, s * keep, l) }
const chroma = (h) => { const v = rgb(h); return (Math.max(...v) - Math.min(...v)) / 255 }
const push = (c, to, ok) => { for (let t = 0; t <= 1; t += .04) { const m = mix(c, to, t); if (ok(m)) return m } return to }
function inks(brand) {
  const c = brand.colors, all = [c.ink, c.paper, c.primary, c.tint].sort((a, b) => lum(a) - lum(b))
  let dark = all[0], light = all.at(-1)
  if (lum(light) < .75) light = mix(light, "#ffffff", .8)
  if (lum(dark) > .06) dark = push(dark, "#000000", (m) => lum(m) < .05)
  let hot = c.primary, glow = c.accent
  const flat = chroma(hot) < .16 && chroma(glow) < .16
  // Little color: the picture lives on contrast, so the two take opposite ends.
  if (flat) { hot = mix(dark, light, .1); glow = mix(light, dark, .16) }
  else {
    if (chroma(glow) < .1) glow = mix(hot, light, .55)
    if (chroma(hot) < .1) hot = push(glow, dark, (m) => contrast(m, glow) > 1.7)
    if (lum(glow) < lum(hot)) [glow, hot] = [hot, glow]
    glow = push(glow, light, (m) => lum(m) > .3)
    hot = push(hot, dark, (m) => contrast(m, glow) > 2 && lum(m) < .3)
    if (lum(hot) < .045) hot = push(hot, light, (m) => lum(m) > .1)
  }
  const cool = flat ? dark : chroma(dark) < .06 ? mix(dark, hot, .16) : dark
  return {
    light, dark: cool, hot, glow,
    cream: mix(light, glow, .22), sand: mix(light, glow, .55),
    sky1: mix(glow, light, flat ? .1 : .08), sky2: mix(glow, light, .32), sky3: mix(glow, light, .6),
    far: flat ? mix(cool, light, .5) : lift(cool, .55, .42), near: flat ? mix(cool, light, .27) : lift(cool, .33, .62), sea: flat ? mix(cool, light, .14) : lift(cool, Math.max(.2, hsl(cool)[2] + .06), .85), deep: mix(cool, "#000000", .3),
    warm: flat ? mix(dark, light, .45) : mix(glow, hot, .42), rust: mix(hot, cool, .3), blush: mix(hot, light, .55),
    ground: flat ? dark : lum(c.primary) < .16 ? c.primary : lift(c.primary, .3, 1),
    lamp: flat ? "#ffffff" : mix(glow, "#fff3c4", .45), leaf: flat ? mix(dark, light, .35) : mix(cool, glow, .34), moss: flat ? mix(dark, light, .6) : mix(cool, glow, .58),
    skin1: flat ? mix(dark, light, .72) : mix(glow, hot, .22), skin2: flat ? mix(dark, light, .4) : mix(hot, cool, .5), skin3: mix(light, hot, .28)
  }
}
export const paint = (svg, brand) => { const c = inks(brand); return svg.replace(/\$([a-z]+\d?)\b/g, (all, k) => { if (!c[k]) throw new Error("no color " + k); return c[k] }) }

// Without colors of its own, a sender gets the template's whole look. With
// them, only its sizes. Settings this version doesn't know are left out.
const themeOf = ({look, shape}, branded) => Object.fromEntries(Object.entries(branded ? shape : merge(look, shape)).filter(([group, values]) => !validateTheme({[group]: values}).length))

// A color too light to read as words gives way to the band's own text color.
const plain = ({color, ...style}) => style
const settle = (blocks, ids) => blocks.map((b) => ids.has(b.id) ? {...b, style: b.type === "button" ? {...b.style, variant: "solid"} : plain(b.style)} : b.columns ? {...b, columns: b.columns.map((c) => settle(c, ids))} : b)

// Rules from before the narrow column get the wide one.
const RATIOS = BLOCKS.columns.style.ratio.options.map((o) => Array.isArray(o) ? o[0] : o)
const known = (blocks) => blocks.map((b) => b.style.ratio === "narrow-left" && !RATIOS.includes("narrow-left") ? {...b, style: {...b.style, ratio: "wide-right"}} : b)

// On a middling main color neither of the brand's own text colors reads, and
// black type on it looks heavy. Such a band takes the accent, or the ink where
// it would run into an accent band.
const lighter = (blocks, {ink, paper, primary}) => {
  if (Math.max(contrast(ink, primary), contrast(paper, primary)) >= 4.5) return blocks
  const bg = (i) => blocks[i]?.style.bg, out = [...blocks]
  for (let i = 0; i < blocks.length; i++) {
    if (bg(i) !== "primary") continue
    let end = i
    while (bg(end + 1) === "primary") end++
    const to = [bg(i - 1), bg(end + 1)].includes("accent") ? "ink" : "accent"
    for (; i <= end; i++) out[i] = {...blocks[i], style: {...blocks[i].style, bg: to}}
  }
  return out
}

// `drawings` are the SVGs by name. Answers with the email and those it uses, painted.
export async function startFrom(mjml, template, brand, drawings) {
  const kit = kitFrom(brand), branded = !!brand?.colors && Object.keys(brand.colors).length > 0
  const doc = {v: 1, theme: themeOf(template, branded), blocks: lighter(known(template.blocks), merge(kit, themeOf(template, branded)).colors)}
  const full = {...doc, meta: {subject: template.subject || ""}}, {html} = await toHtml(mjml, full, kit)
  const ids = new Set(check(full, kit, html).filter((c) => c.title.startsWith("Hard to read")).map((c) => c.id))
  if (ids.size) doc.blocks = settle(doc.blocks, ids)
  const names = new Set([...walk(doc.blocks)].map(({block}) => block.props.src || "").filter((src) => src.startsWith(PICTURES)).map((src) => src.slice(PICTURES.length)))
  const colors = merge(kit, doc.theme)
  return {doc, drawings: Object.fromEntries([...names].filter((name) => Object.hasOwn(drawings, name)).map((name) => [name, paint(drawings[name], colors)]))}
}
