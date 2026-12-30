import {FONT_FILES} from "./font_files.js"

// The brand kit. Blocks refer to colors by role ("primary"), so changing the
// kit restyles every email that has not overridden it, and each role carries
// its own dark value.
export const PLAIN = {
  name: "",
  address: "",
  logo: null, // {src, dark, width, tone}: the picture, one for dark backgrounds, and whether it is itself "dark" or "light"
  colors: {primary: "#1f2937", accent: "#fde68a", ink: "#18181b", muted: "#52525b", paper: "#ffffff", tint: "#f4f4f5", canvas: "#e9e9ec", line: "#d4d4d8"},
  darkFill: {primary: "#374151", accent: "#6b5310", ink: "#0a0a0b", muted: "#52525b"},
  dark: {primary: "#c7d2fe", accent: "#fde68a", ink: "#f4f4f5", muted: "#a1a1aa", paper: "#18181b", tint: "#27272a", canvas: "#0f0f11", line: "#3f3f46"},
  fonts: {heading: "Helvetica", body: "Helvetica"},
  headingWeight: 700,
  sizes: {h1: 34, h2: 24, h3: 19, body: 16},
  button: {radius: 6, size: 16, padV: 13, padH: 24},
  padX: 40
}

export const HEADING_WEIGHTS = [[400, "Regular"], [700, "Bold"]]

export const COLOR_ROLES = [["primary", "Primary"], ["accent", "Accent"], ["ink", "Text"], ["muted", "Quiet text"], ["paper", "Paper"], ["tint", "Tint"], ["canvas", "Behind the email"], ["line", "Lines"]]

const DEVICE_FONTS = {
  "Georgia": "'Times New Roman', serif",
  "Helvetica": "Arial, sans-serif",
  "Courier New": "Courier, monospace"
}
// The app's own font files, each with the font most like it on people's
// devices. Gmail and Outlook show that one. The files come from the app, never
// from Google, which would learn each reader's IP address.
export const WEB_FONTS = {
  "Fraunces": "Georgia",
  "Literata": "Georgia",
  "Zilla Slab": "Georgia",
  "Gloock": "Georgia",
  "Young Serif": "Georgia",
  "Instrument Sans": "Helvetica",
  "Nunito": "Helvetica",
  "Bricolage Grotesque": "Helvetica",
  "Gabarito": "Helvetica",
  "Big Shoulders Display": "Helvetica",
  "Courier Prime": "Courier New"
}
export const isWebFont = (name) => Object.hasOwn(WEB_FONTS, name)
export const similarFont = (name) => isWebFont(name) ? WEB_FONTS[name] : name
export const fontStack = (name) => `${/\s/.test(name) ? `'${name}'` : name}, ${isWebFont(name) ? fontStack(WEB_FONTS[name]) : DEVICE_FONTS[name] || "Arial, sans-serif"}`
export const FONTS = [...Object.keys(DEVICE_FONTS), ...Object.keys(WEB_FONTS)]

// What loads them. `families` is {name: [kinds]}, a kind is 400, 700, 400i or
// 700i (italic), and `at` is the address of /fonts/. Without an italic of its own
// a font is slanted by the mail app. One with a single weight is a headline
// font that looks bad slanted or thickened, so its one file is used for all.
export const ALL_KINDS = ["400", "700", "400i", "700i"]
export function fontFaces(families, at) {
  const face = (name, weight, italic, file) => `@font-face{font-family:'${name}';font-weight:${weight};${italic ? "font-style:italic;" : ""}font-display:swap;src:url(${at}${file}) format('woff2')}`
  return Object.entries(families).filter(([name]) => isWebFont(name)).flatMap(([name, kinds]) => {
    const files = FONT_FILES[name], slants = [...new Set(kinds.map((kind) => kind.endsWith("i")))]
    if (!files[700]) return slants.map((italic) => face(name, "400 700", italic, files[400]))
    return kinds.filter((kind) => files[kind]).map((kind) => face(name, parseInt(kind), kind.endsWith("i"), files[kind]))
  }).join("")
}
// A page of the app has them all at hand. A browser gets only those it shows.
export const allFontFaces = (at) => fontFaces(Object.fromEntries(Object.keys(WEB_FONTS).map((name) => [name, ALL_KINDS])), at)

const lum = (hex) => {
  const h = hex.length === 4 ? "#" + [...hex.slice(1)].map((x) => x + x).join("") : hex
  const v = [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((x) => x <= 0.03928 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4)
  return 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
}
export const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05) }
export const isDark = (hex) => lum(hex) < 0.2125

// Mix two hex colors. Used to derive a dark value when a role is changed.
const mix = (a, b, t) => "#" + [1, 3, 5].map((i) => Math.round(parseInt(a.slice(i, i + 2), 16) * (1 - t) + parseInt(b.slice(i, i + 2), 16) * t).toString(16).padStart(2, "0")).join("")
const toward = (hex, to, enough) => { let out = hex, t = 0; while (!enough(out) && t < 1) { t = Math.min(1, t + 0.05); out = mix(hex, to, t) } return out }
const PAPERS = ["paper", "tint", "canvas"]

// The change to a look that gives a role a new color. Its dark values follow:
// one that reads as text on dark paper, and one that light text reads on.
export function recolor(role, hex, brand) {
  const patch = {colors: {[role]: hex}}
  if (PAPERS.includes(role)) return patch
  // Words are read for longer than a link or a line, so they get more.
  patch.dark = {[role]: toward(hex, "#ffffff", (c) => contrast(c, brand.dark.paper) >= (role === "ink" ? 13 : 5.5))}
  if (role === "line") return patch
  // White or near black text is the same in both modes, so the color stays too.
  // Only a color that takes the words' own color has to go deep.
  const text = textOn({...brand, colors: {...brand.colors, [role]: hex}}, role)
  if (text.startsWith("#")) return {...patch, darkFill: {[role]: hex}}
  const deep = text === "on" ? hex : toward(hex, "#000000", (c) => contrast(c, brand.dark.ink) >= 4.5)
  // Black on black would hide a button's edges.
  patch.darkFill = {[role]: toward(deep, "#ffffff", (c) => contrast(c, brand.dark.paper) >= 1.2)}
  return patch
}

// A role has one light value and up to two dark ones: as text or a line, and as
// a fill behind text. "on" is text on a deep color, "deep" is brand color that
// must stay deep. Both are the same in light and dark.
export function roleHex(brand, role, {dark = false, fill = false} = {}) {
  if (role.startsWith("#")) return role
  if (role === "on") return "#ffffff"
  if (role === "deep") return brand.colors.primary
  if (!dark) return brand.colors[role]
  return (fill && brand.darkFill?.[role]) || brand.dark[role]
}
// The text role that reads on a given fill, or a fixed near black for a
// middling color that neither reads on. A custom hex fill does not change in
// dark mode, so its text must not either.
export function textOn(brand, fill) {
  if (fill === "on") return contrast(brand.colors.primary, "#ffffff") >= 4.5 ? "deep" : brand.dark.canvas
  const hex = roleHex(brand, fill), light = !isDark(hex), reads = contrast(brand.colors.ink, hex) >= 4.5
  if (fill.startsWith("#")) { if (light && reads) return brand.colors.ink }
  // An email restyled for night has light text of its own on dark paper.
  else if (reads && (light || PAPERS.includes(fill))) return "ink"
  if (contrast("#ffffff", hex) >= 4.5) return "on"
  return contrast(brand.dark.canvas, hex) >= 4.5 ? brand.dark.canvas : "#000000"
}
const shows = (brand, role, bg, need) => contrast(roleHex(brand, role), roleHex(brand, bg)) >= need
export const linkOn = (brand, bg) => textOn(brand, bg) === "ink" && bg !== "accent" && shows(brand, "primary", bg, 4.5) ? "primary" : textOn(brand, bg)
export const quietOn = (brand, bg) => textOn(brand, bg) === "ink" && PAPERS.includes(bg) && shows(brand, "muted", bg, 4.5) ? "muted" : textOn(brand, bg)
export function buttonOn(brand, bg, {fill, variant}) {
  // A band in the main color would hide a button in it.
  const same = roleHex(brand, bg) === roleHex(brand, "primary")
  fill ||= !isDark(roleHex(brand, bg)) ? bg === "accent" || same ? "ink" : "primary" : textOn(brand, bg) === "ink" && shows(brand, "primary", bg, 4.5) ? "primary" : "on"
  if (variant === "outline") return {fill, label: fill}
  // A light button keeps its own color in dark mode, instead of turning to mud.
  if (fill !== "on" && !isDark(roleHex(brand, fill))) fill = roleHex(brand, fill)
  return {fill, label: textOn(brand, fill)}
}

// How a sign-up form looks, on its page and in the code for the owner's site.
// Everything in it can be read, whatever colors the kit has. A form has no dark
// mode, and its boxes are always white.
export function formStyle(brand) {
  const {paper, canvas, line} = brand.colors, on = (role) => roleHex(brand, role)
  const ink = on(textOn(brand, "paper")), button = buttonOn(brand, "paper", {})
  const seen = (hex, need, ...papers) => papers.every((p) => contrast(hex, p) >= need)
  return {
    primary: on(button.fill), on_primary: on(button.label),
    ink, quiet: on(quietOn(brand, "paper")), link: on(linkOn(brand, "paper")), paper, line, canvas, canvas_tone: isDark(canvas) ? "dark" : "light",
    name: on(linkOn(brand, "canvas")), canvas_quiet: on(quietOn(brand, "canvas")),
    field: toward(line, isDark(paper) ? "#ffffff" : "#000000", (hex) => seen(hex, 3, paper)),
    problem: ["#be123c", "#fda4af"].find((hex) => seen(hex, 4.5, paper)) || ink,
    heading_font: fontStack(brand.fonts.heading), body_font: fontStack(brand.fonts.body), heading_weight: brand.headingWeight,
    font_faces: fontFaces({[brand.fonts.body]: ALL_KINDS, [brand.fonts.heading]: ALL_KINDS}, "/fonts/"),
    radius: `${Math.min(brand.button.radius, 24)}px`, field_radius: `${Math.min(brand.button.radius, 10)}px`
  }
}
