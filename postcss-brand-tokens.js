// Lets an install change the app's colours and font without a rebuild.
//
// The views use about 1,900 Tailwind classes like bg-zinc-900. This runs after
// Tailwind and wraps each colour in the variable for the job it does, keeping
// today's value as the fallback:
//
//   color: rgb(24 24 27 / 1)  ->  color: var(--brand-text, rgb(24 24 27 / 1))
//
// No variable is set by default, so the page looks the same. BRAND_STYLESHEET
// sets them (see docs/self-hosting.md). This has to look at the finished CSS
// because a shade alone doesn't say what it is for: zinc-900 is text in light
// mode and a card in dark mode.
//
// `strip` undoes it, so a test can prove the fallbacks are Tailwind's own CSS.
const colors = require("tailwindcss/colors")

const FAMILIES = {
  neutral: [colors.zinc, colors.gray],
  accent: [colors.orange],
  success: [colors.emerald, colors.green],
  warning: [colors.amber, colors.yellow],
  error: [colors.rose, colors.red],
  info: [colors.blue, colors.sky]
}

// "r,g,b" -> {family, shade}
const PALETTE = {
  "255,255,255": {family: "neutral", shade: 0},
  "0,0,0": {family: "neutral", shade: 1000},
  // Tom Select's own text and border.
  "48,48,48": {family: "neutral", shade: 800},
  "208,208,208": {family: "neutral", shade: 300},
  // Hand-picked dark tints from DESIGN.md.
  "45,27,14": {family: "accent", shade: 950},
  "45,31,8": {family: "warning", shade: 950}
}
for (const [family, palettes] of Object.entries(FAMILIES)) {
  for (const palette of palettes) {
    for (const [shade, hex] of Object.entries(palette)) {
      PALETTE[hexToRgb(hex)] ||= {family, shade: Number(shade)}
    }
  }
}

// Other people's widgets, brand artwork and places that must keep their colour
// whatever the theme: email previews are always white, red buttons stay red.
const LEFT_ALONE = /CodeMirror|cm-|editor-|easymde|pcr-|iti|trix|tribute|electron|todesktop|::backdrop|iframe|pricing|\.brand-|is-destructive \.confirm-dialog__confirm|button-red|cloudinary|\\\[\\?#|code-editor|sortable|theme-/
const COLOR = /#[0-9a-f]{3,8}\b|rgba?\((?:[^()]|\([^()]*\))*\)|var\(--(?:primary|secondary)-\d+\)/gi

const SECONDARY_BUTTON = /\.button-secondary|\.button-alternative|btn-editorial--secondary|\.pagy a/
const FOCUS = /:focus|\.focus\b|focus-visible|select2-border/

function hexToRgb(hex) {
  let digits = hex.slice(1)
  if (digits.length < 6) digits = digits.replace(/./g, "$&$&")
  return [0, 2, 4].map((i) => parseInt(digits.slice(i, i + 2), 16)).join(",")
}

function parse(color) {
  const variable = color.match(/^var\(--(?:primary|secondary)-(\d+)\)$/i)
  if (variable) return {family: "accent", shade: Number(variable[1]), alpha: 1}
  if (color.startsWith("#")) {
    if (color.length === 5 || color.length === 9) return null
    return withAlpha(PALETTE[hexToRgb(color)], 1)
  }
  const [r, g, b, alpha] = color.slice(color.indexOf("(") + 1, -1).split(/[\s,/]+/)
  return withAlpha(PALETTE[[r, g, b].join(",")], alpha === undefined || alpha.startsWith("var") ? 1 : Number(alpha))
}

function withAlpha(entry, alpha) {
  // Fully see-through colours are the far ends of gradients.
  return entry && alpha > 0 ? {...entry, alpha} : null
}

const kindOf = (prop) => {
  if (/^--tw-ring-offset-color$/.test(prop)) return "offset"
  if (/^--tw-ring-color$/.test(prop)) return "ring"
  if (/^--tw-gradient-(from|to|stops)$/.test(prop)) return "gradient"
  if (/^--tw-prose-(?!invert|pre|kbd)/.test(prop)) return "prose"
  if (/^(color|fill|stroke|caret-color|text-decoration-color)$/.test(prop)) return "text"
  if (/^background(-color)?$/.test(prop)) return "background"
  if (/^(border|outline)/.test(prop)) return "border"
  if (prop === "box-shadow") return "shadow"
  if (prop === "--sq-grid") return "border"
  if (prop === "--sq-ring") return "background"
  if (/^--lw-accent/.test(prop)) return prop.endsWith("tint") ? "background" : "text"
}

const STATES = ["success", "warning", "error", "info"]

// The name of the variable for a colour, without --brand-, or nothing.
function roleFor({kind, prop, selector, dark, family, shade, alpha}) {
  const hover = /:hover/.test(selector)
  const focus = FOCUS.test(selector)
  const state = STATES.includes(family)
  const faded = alpha < 1

  if (/\[type=.?(checkbox|radio)/.test(selector) && family === "info") return kind === "text" ? "button" : "focus"
  if (kind === "ring") {
    if (family === "accent" || family === "info") return "focus"
    if (family === "error") return "error"
    if (shade === 0) return
    return focus ? "focus" : "border"
  }
  if (kind === "offset") return "card"
  if (kind === "shadow") return family === "accent" ? (focus ? "focus" : "button") : undefined
  if (kind === "prose") {
    if (/links/.test(prop)) return "link"
    return /hr|border|bullets/.test(prop) ? "border" : "text"
  }

  if (kind === "gradient") {
    if (family === "neutral") return dark ? "card" : shade === 0 ? "card" : undefined
    if (family !== "accent") return
    // The phone menu: a panel over a tint that covers the page.
    if (/(primary|secondary)-/.test(selector)) return /primary-(700|800)/.test(selector) && !dark ? "card" : "page"
    return "accent-wash"
  }

  if (kind === "text") {
    if (SECONDARY_BUTTON.test(selector) && !state) return "secondary-label"
    if (state) return family
    if (family === "accent") {
      if (prop === "fill") return "button"
      // Breadcrumbs, which are grey in light mode.
      if (/text-primary-300/.test(selector)) return "text-muted"
      return hover ? "link-hover" : "link"
    }
    if (/(^|[\s,])a(:hover)?$/.test(selector.replace(/:(where|is)\([^)]*\)/g, ""))) return hover ? "link-hover" : "link"
    if (dark) {
      // Dark text in dark mode sits on a light button.
      if (shade >= 900) return "button-label"
      if (shade >= 700) return "border"
      return shade >= 400 ? "text-muted" : "text"
    }
    if (shade === 0) return "button-label"
    if (shade <= 300) return "border"
    return shade < 700 ? "text-muted" : "text"
  }

  if (kind === "background") {
    if (SECONDARY_BUTTON.test(selector) && !state) return hover ? "secondary-hover" : "secondary"
    if (family === "accent") {
      if (faded || shade <= 200 || (dark && shade >= 800)) return "accent-wash"
      return hover ? "button-hover" : "button"
    }
    if (state) return faded || shade <= 100 || (dark && shade >= 700) ? `${family}-wash` : family
    if (dark) {
      if (shade === 1000) return
      if (shade <= 200) return faded ? "fill" : hover ? "button-hover" : "button"
      if (shade === 950) return "page"
      if (shade === 900) return faded ? "page" : "card"
      return "fill"
    }
    if (shade === 0) return "card"
    if (shade === 50) return "page"
    if (shade <= 300) return "fill"
    // Dark fills in light mode are the buttons of the sending setup.
    if (shade >= 800 && !faded) return hover ? "button-hover" : "button"
    return
  }

  if (kind === "border") {
    if (SECONDARY_BUTTON.test(selector) && !state) return "secondary-border"
    if (focus && (family === "accent" || family === "info")) return "focus"
    if (family === "accent") {
      if (faded || shade <= 300 || shade >= 700) return "accent-border"
      return "menu-active"
    }
    if (state) return !faded && shade >= 500 && shade <= 700 && !dark ? family : `${family}-border`
    if (shade === 0) return
    if (faded) return "border"
    if (dark) return shade === 800 ? "border" : "field-border"
    return shade <= 200 ? "border" : "field-border"
  }
}

// What a role falls back to before today's value. "scope" variables are set in
// application.css: a menu item and a small label pick their own text colour.
const CHAINS = {
  "text": ["scope-text", "text"],
  "text-muted": ["scope-muted", "text-muted"],
  "fill": ["scope-fill", "fill"],
  "button-label": ["scope-on-panel", "button-label"],
  "link-hover": ["link-hover", "link"]
}

const chain = (role) => (CHAINS[role] || [role]).map((name) => `--brand-${name}`)
const wrap = (names, value) =>
  names.reduceRight((inner, name) => `var(${name}${inner === null ? "" : `, ${inner}`})`, value)

const plugin = () => ({
  postcssPlugin: "brand-tokens",
  OnceExit(root, {Declaration, AtRule}) {
    root.walkRules((rule) => {
      const selector = rule.selector
      // `dark` also turns up inside made-up class names, like .\!dark.
      const dark = /dark/.test(selector)
      const uppercase = rule.nodes.some((n) => n.prop === "text-transform" && n.value === "uppercase")

      rule.each((decl) => {
        if (decl.type !== "decl" || decl.value.includes("var(--brand-")) return
        const {prop} = decl

        if (prop === "font-family") {
          if (/Geist Mono/.test(decl.value)) decl.value = wrap(["--brand-font-mono"], decl.value)
          else if (/Geist/.test(decl.value)) decl.value = wrap(["--brand-font"], decl.value)
          return
        }
        if (prop === "text-transform" && decl.value === "uppercase") return void (decl.value = wrap(["--brand-label-case"], "uppercase"))
        if (prop === "letter-spacing" && parseFloat(decl.value) > 0) return void (decl.value = wrap(["--brand-label-spacing"], decl.value))
        if (prop === "font-weight" && uppercase) return void (decl.value = wrap(["--brand-label-weight"], decl.value))
        if (prop === "font-size" && /^(10px|11px|0?\.65rem)$/.test(decl.value)) return void (decl.value = wrap(["--brand-label-size"], decl.value))

        const kind = kindOf(prop)
        if (!kind || LEFT_ALONE.test(selector)) return
        let extra
        decl.value = decl.value.replace(COLOR, (color) => {
          const parsed = parse(color)
          const role = parsed && roleFor({kind, prop, selector, dark, ...parsed})
          if (!role) return color
          let names = chain(role)
          if (role === "text-muted" && uppercase) names = ["--brand-scope-muted", "--brand-label", "--brand-text-muted"]
          if (prop === "color") {
            // `.dark a` outranks every class, so it asks the class's colour first.
            // A class whose variable isn't set leaves the link as it is today.
            if (/dark.* a(:hover)?$/.test(selector)) {
              extra = {prop: "--brand-scope-plain", value: /:hover/.test(selector) ? wrap(names, color) : color}
              names = ["--brand-ink", ...names]
            } else if (/\./.test(selector)) {
              extra = {prop: "--brand-ink", value: wrap([...names, "--brand-scope-plain"], null)}
            }
          }
          return wrap(names, color)
        })
        if (extra) decl.after(new Declaration(extra))
      })
    })
    // Without this a paragraph's colour would reach the links inside it.
    root.append(new AtRule({name: "property", params: "--brand-ink", nodes: [
      new Declaration({prop: "syntax", value: '"*"'}),
      new Declaration({prop: "inherits", value: "false"})
    ]}))
  }
})
plugin.postcss = true

// Puts back the CSS as it was before the plugin.
function strip(root) {
  root.walkAtRules("property", (rule) => { if (rule.params === "--brand-ink") rule.remove() })
  root.walkDecls((decl) => {
    if (decl.prop === "--brand-ink" || decl.prop === "--brand-scope-plain") return void decl.remove()
    decl.value = unwrap(decl.value)
  })
  return root
}

function unwrap(value) {
  for (let start; (start = value.indexOf("var(--brand-")) >= 0;) {
    let depth = 0, comma = -1, end = start + 3
    for (; end < value.length; end++) {
      if (value[end] === "(") depth++
      if (value[end] === ")" && --depth === 0) break
      if (value[end] === "," && depth === 1 && comma < 0) comma = end
    }
    if (comma < 0) break
    value = value.slice(0, start) + value.slice(comma + 1, end).trim() + value.slice(end + 1)
  }
  return value
}

module.exports = plugin
module.exports.strip = strip
