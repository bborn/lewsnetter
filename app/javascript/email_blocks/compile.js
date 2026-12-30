// Document + brand -> MJML. The canvas and the sent email use this same
// function, so what you edit is what goes out.
import {BLOCKS} from "./registry.js"
import {esc, token, fillTags} from "./markup.js"
import {PLAIN, isDark, fontStack, fontFaces, ALL_KINDS, isWebFont, similarFont, roleHex, textOn, linkOn} from "./brand.js"
import {walk, merge} from "./document.js"

export const WIDTH = 600
export const CLIP = 102 * 1024
const RATIOS = {even: null, "wide-left": [2, 1], "wide-right": [1, 2], "narrow-left": [1, 4], "narrow-right": [4, 1]}
// Space between a column's own background and what is on it. Less in a narrow one.
const CARD = 20
// Narrow phones, and the space beside the email on them.
const PHONE = 375, EDGE = 24

export const brandFor = (brand, doc) => merge(brand, doc.theme || {})
// A saved brand kit says only what differs from the plain look.
export const kitFrom = (saved) => merge(PLAIN, saved || {})

// Block default -> brand kit -> what this block overrides.
export function resolve(block, brand) {
  const def = BLOCKS[block.type], out = {...def.defaults.style, ...def.defaults.kinds?.[block.style?.kind]}
  for (const [k, f] of Object.entries(def.style)) if (f.inherit) out[k] = f.inherit(block, brand)
  return {...out, ...block.style}
}

// What a block has on phones. A heading as big as the brand's headings stops at
// 48 there. A size set on the block is kept as it is, and the checks speak up.
export const BIGGEST_ON_PHONES = 48
export function onPhones(block, brand) {
  const own = block.mobile || {}
  if (block.type !== "heading" || own.size !== undefined || block.style?.size !== undefined || resolve(block, brand).size <= BIGGEST_ON_PHONES) return own
  return {...own, size: BIGGEST_ON_PHONES}
}

// What is behind a block inside a column: the column's own background, or the
// whole row's.
export const behind = (style, column, bg) => { const own = style[`bg${column + 1}`]; return own && own !== "none" ? own : bg }

// Where a column sits in its row, and the room for what is in it.
function columnIn(s, count, i, usable) {
  const parts = RATIOS[s.ratio] && count === 2 ? RATIOS[s.ratio] : Array(count).fill(1), share = parts[i] / parts.reduce((a, b) => a + b, 0)
  const left = s.gap * i / count, right = s.gap * (count - 1 - i) / count, room = usable * share - left - right
  const side = behind(s, i, null) ? Math.min(CARD, Math.round(room * 0.12)) : 0
  return {share, left, right, side, width: room - side * 2}
}

// The room for a block on a computer and on a phone.
export function roomFor(parent, brand) {
  if (!parent) return {computer: WIDTH - brand.padX * 2, phone: PHONE - EDGE * 2}
  const s = resolve(parent.block, brand), {share, side, width} = columnIn(s, parent.block.columns.length, parent.column, WIDTH - (s.bleed ? 0 : brand.padX * 2))
  return {computer: width, phone: (PHONE - (s.bleed ? 0 : EDGE * 2)) * (s.stack === "keep" ? share : 1) - side * 2}
}

export function compile(doc, baseBrand, {preview = false, dark = false, similarFonts = false, fontsAt = baseBrand.fontsAt, asset = (s) => s} = {}) {
  let brand = brandFor(baseBrand, doc)
  // As Gmail and Outlook show it.
  if (similarFonts) brand = {...brand, fonts: {heading: similarFont(brand.fonts.heading), body: similarFont(brand.fonts.body)}}
  const webFonts = isWebFont(brand.fonts.heading) || isWebFont(brand.fonts.body), kinds = {heading: new Set(), body: new Set()}
  const used = new Set(), phone = [], alts = {}

  const context = (block, bg, width, padX) => {
    const ink = textOn(brand, bg), onDark = isDark(roleHex(brand, bg))
    const c = {
      brand, asset, width, padX, onDark, bg, ink,
      nightDark: isDark(roleHex(brand, bg, {dark: true, fill: true})),
      on: (fill) => textOn(brand, fill),
      link: linkOn(brand, bg),
      hex: (r) => { if (!r.startsWith("#")) used.add(r); return roleHex(brand, r) },
      // With the words set in it, for the kinds of the font they need: italic, and
      // bold inside regular.
      font: (role, weight = 400, html = "") => {
        const bold = /<(strong|b)\b/.test(html), own = weight > 500 ? "700" : "400", add = (kind) => kinds[role].add(kind)
        add(own); if (bold) add("700")
        if (/<(em|i)\b/.test(html)) { add(`${own}i`); if (bold) add("700i") }
        return fontStack(brand.fonts[role])
      },
      // Alt text takes the image's color. Without one it is black, even on black.
      alt: () => { alts[token(ink)] = c.hex(ink); return c.cls(`alt-${token(ink)}`) },
      cls: (extra = "") => {
        const names = [preview && `lwb b-${block.id}`, hasPhone(block) && `m-${block.id}`, extra].filter(Boolean).join(" ")
        return names ? `css-class="${names}"` : ""
      },
      text: ({size, lineHeight, align, font, color, html, padTop = 0, plain: extra, caps}) => {
        const own = `k-${token(color)}${webFonts && font === "heading" ? " fh" : ""}`
        return `<mj-text ${extra && padTop ? `css-class="${own}"` : c.cls(`tx ${own}`)} font-size="${size}px" line-height="${lineHeight}" align="${align}" color="${c.hex(color)}" font-family="${c.font(font, font === "heading" ? brand.headingWeight : caps ? 600 : 400, html)}" ${font === "heading" && brand.headingWeight ? `font-weight="${brand.headingWeight}"` : ""} ${caps ? 'text-transform="uppercase" letter-spacing="1.5px" font-weight="600"' : ""} padding="${padTop}px 0 0">${html}</mj-text>`
      }
    }
    return c
  }
  const hasPhone = (b) => Object.keys(onPhones(b, brand)).length > 0

  const phoneRules = (b, top) => {
    const m = onPhones(b, brand), sel = `.m-${b.id}`
    if (m.hidden) return phone.push(`${sel}{display:none!important}`)
    const css = []
    if (m.size) css.push(`${sel}>div,${sel} h1,${sel} h2,${sel} h3,${sel} a,.cpn${sel} p{font-size:${m.size}px!important}`)
    if (m.lineHeight) css.push(`${sel}>div,${sel} h1,${sel} h2,${sel} h3{line-height:${m.lineHeight}!important}`)
    if (m.align) css.push(`${sel},${sel}>div{text-align:${m.align}!important}${sel}>table{margin-${m.align === "left" ? "right" : "left"}:auto!important;${m.align === "center" ? "margin-right:auto!important" : `margin-${m.align}:0!important`}}`)
    if (m.width) css.push(`${sel}>table{width:${m.width}%!important}${sel} td{width:auto!important}`)
    if (m.full) css.push(`${sel}>table{width:100%!important}${sel} a,.cpn${sel} p{display:block!important}`)
    // Space belongs to the section for a top-level block, to the cell inside columns.
    const box = top ? `.s-${b.id}>table>tbody>tr>td` : sel
    if (m.padTop !== undefined) css.push(`${box}{padding-top:${m.padTop}px!important}`)
    if (m.padBottom !== undefined) css.push(`${box}{padding-bottom:${m.padBottom}px!important}`)
    phone.push(css.join(""))
  }

  const inner = (block, ctx) => BLOCKS[block.type].compile({...block, style: resolve(block, brand)}, ctx)

  const section = (block) => {
    const s = resolve(block, brand), bg = s.bg && s.bg !== "none" ? s.bg : "paper"
    const c = context(block, bg, WIDTH, brand.padX)
    if (hasPhone(block)) phoneRules(block, true)
    const padX = s.bleed ? 0 : brand.padX
    // On a columns block the section itself is what you select and hide.
    const isCols = block.type === "columns"
    const cls = [`bg-${token(bg)}`, hasPhone(block) && `s-${block.id}`, preview && `top-${block.id}`, isCols && preview && `lwb b-${block.id}`, isCols && hasPhone(block) && `m-${block.id}`, !s.bleed && "px"].filter(Boolean).join(" ")
    const attrs = `css-class="${cls}" background-color="${c.hex(bg)}" padding="${s.padTop}px ${padX}px ${s.padBottom}px"`
    if (!isCols) return `<mj-section ${attrs}><mj-column>${inner(block, c)}</mj-column></mj-section>`

    const cols = block.columns.map((list, i) => ({list, i}))
    const mj = cols.map(({list, i}) => {
      const {share, left, right, side, width} = columnIn(s, cols.length, i, WIDTH - padX * 2)
      const own = behind(s, i, null), back = own || bg
      const body = list.map((child) => {
        const cs = resolve(child, brand)
        if (hasPhone(child)) phoneRules(child, false)
        const cc = context(child, back, width, 0)
        const first = child === list[0], last = child === list.at(-1)
        // The first and last blocks in a column sit flush with its edges.
        const top = child.style.padTop ?? (first ? side : Math.min(cs.padTop, 14)), bottom = child.style.padBottom ?? (last ? side : Math.min(cs.padBottom, 14))
        return spaced(inner(child, cc), top, bottom, side)
      }).join("") || (preview ? `<mj-text css-class="empty-col empty-${block.id}-${i}" align="center" color="${c.hex("muted")}" font-size="14px" font-family="${c.font("body")}" padding="28px 8px">Drop a block here</mj-text>` : "")
      return `<mj-column css-class="col${preview ? ` cell-${block.id}-${i}` : ""}${i === cols.length - 1 ? " col-last" : ""}${s.stack === "reverse" && i === 0 ? " col-first" : ""}${own ? ` cbg-${token(own)}` : ""}" ${own ? `inner-background-color="${c.hex(own)}"` : ""} direction="ltr" width="${(share * 100).toFixed(3)}%" vertical-align="${s.valign}" padding="0 ${+right.toFixed(2)}px 0 ${+left.toFixed(2)}px">${body}</mj-column>`
    })
    if (s.stack === "keep") return `<mj-section ${attrs}><mj-group>${mj.join("").replaceAll('css-class="col', 'css-class="kcol')}</mj-group></mj-section>`
    // Source order is phone order; rtl puts the desktop order back.
    return s.stack === "reverse"
      ? `<mj-section ${attrs} direction="rtl">${mj.reverse().join("").replace("col-last", "").replace("col-first", "col-last")}</mj-section>`
      : `<mj-section ${attrs}>${mj.join("")}</mj-section>`
  }

  const body = doc.blocks.map(section).join("\n")
  const canvas = "canvas"; used.add(canvas); used.add("primary")
  const darkCss = [...used].map((r) => {
    const v = roleHex(brand, r, {dark: true}), f = roleHex(brand, r, {dark: true, fill: true})
    return `.bg-${r},.bg-${r}>table{background:${f}!important;background-color:${f}!important}.cbg-${r}>table>tbody>tr>td>table{background:${f}!important;background-color:${f}!important}.k-${r}>div,a.k-${r},.btn.k-${r} a,.btn.k-${r} p{color:${v}!important}.btn.f-${r} td,.btn.f-${r} a{background:${f}!important}.bd-${r} td{border-color:${v}!important}.ln-${r}>p{border-top-color:${v}!important}.alt-${r} img{color:${v}!important}`
  }).join("") + (brand.logo?.dark ? ".lg-day{display:none!important}.lg-night{display:inline-block!important}" : "") + `body,.body-bg,.body-bg>div{background-color:${brand.dark.canvas}!important}`
  const altCss = Object.entries(alts).map(([r, hex]) => `.alt-${r} img{color:${hex};font-family:${fontStack(brand.fonts.body)}}`).join("")
  const phoneCss = `.px>table>tbody>tr>td{padding-left:${EDGE}px!important;padding-right:${EDGE}px!important}.col>table>tbody>tr>td{padding-left:0!important;padding-right:0!important;padding-bottom:28px!important}.col-last>table>tbody>tr>td{padding-bottom:0!important}${phone.join("")}`

  return `<mjml lang="en"><mj-head>${doc.meta?.subject ? `<mj-title>${esc(doc.meta.subject.slice(0, 10000).replace(/\{\{[\s\S]*?\}\}|\{%[\s\S]*?%\}/g, "").replace(/[{}]/g, ""))}</mj-title>` : ""}<mj-raw><meta name="color-scheme" content="light dark" /><meta name="supported-color-schemes" content="light dark" /></mj-raw><mj-style>${altCss}@media (max-width:479px){${phoneCss}}${dark ? darkCss : preview ? "" : `@media (prefers-color-scheme:dark){${darkCss}}`}</mj-style>${webFonts ? fontStyles(brand, preview ? {heading: ALL_KINDS, body: ALL_KINDS} : kinds, fontsAt) : ""}</mj-head><mj-body css-class="body-bg" width="${WIDTH}px" background-color="${brand.colors.canvas}">${body}</mj-body></mjml>`
}

// Fonts of ours, in style blocks of their own: Gmail drops a whole block when it
// doesn't like something in it, and the phone and dark rules must stay. Outlook
// on Windows turns text into Times when it meets @font-face, so it doesn't see
// that, and is told which font to use instead.
const FONTS_AT = /^https?:\/\/[a-z0-9.-]+(:\d+)?\/fonts\/$/i
function fontStyles(brand, kinds, at) {
  if (!FONTS_AT.test(at || "")) return ""
  const {heading, body} = brand.fonts, families = {}
  for (const [role, name] of Object.entries({heading, body})) families[name] = [...new Set([...families[name] || [], ...kinds[role]])].sort()
  const only = (name) => `{font-family:${fontStack(name)}!important}`
  const outlook = `${isWebFont(body) ? `*${only(similarFont(body))}.cpn *${only("Courier New")}` : ""}.fh *${only(similarFont(heading))}`
  return `<mj-raw><!--[if !mso]><!--><style type="text/css">${fontFaces(families, at)}</style><!--<![endif]--><!--[if mso]><style type="text/css">${outlook}</style><![endif]--></mj-raw>`
}

// Vertical space inside a column goes on the MJML element itself.
function spaced(mjml, top, bottom, side = 0) {
  const tags = [...mjml.matchAll(/<mj-(text|image|button|divider)\b[^>]*?padding="([^"]*)"/g)]
  if (!tags.length) return mjml
  const set = (src, m, t, b) => src.slice(0, m.index) + m[0].replace(/ padding="[^"]*"/, ` padding="${t}px ${side}px ${b}px"`) + src.slice(m.index + m[0].length)
  if (tags.length === 1) return set(mjml, tags[0], top, bottom)
  const last = tags.at(-1), lastTop = parseInt(last[2]) || 0
  const middle = tags.slice(1, -1).reverse().reduce((out, m) => side ? set(out, m, parseInt(m[2]) || 0, 0) : out, set(mjml, last, lastTop, bottom))
  return set(middle, tags[0], top, 0)
}

export const toHtml = async (mjml2html, doc, brand, opts = {}) => {
  // MJML's own list of fonts all come from Google, so it gets an empty one.
  const {html, errors} = await mjml2html(compile(doc, brand, opts), {fonts: {}, validationLevel: "soft", keepComments: true})
  const out = html.replace(/^\s+/gm, "").replace(/\n{2,}/g, "\n")
  return {html: opts.person ? fillTags(out, opts.person, opts.wrapTag) : out, errors: errors || []}
}

export const bytes = (s) => new TextEncoder().encode(s).length
export const allBlocks = (doc) => [...walk(doc.blocks)]
