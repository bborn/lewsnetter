// The brand kit. Blocks refer to colors by role ("primary"), so changing the
// kit restyles every email that has not overridden it, and each role carries
// its own dark value.
export const PLAIN = {
  name: "",
  address: "",
  colors: {primary: "#1f2937", accent: "#fde68a", ink: "#18181b", muted: "#52525b", paper: "#ffffff", tint: "#f4f4f5", canvas: "#e9e9ec", line: "#d4d4d8"},
  darkFill: {primary: "#374151", accent: "#6b5310", ink: "#0a0a0b", muted: "#52525b"},
  dark: {primary: "#c7d2fe", accent: "#fde68a", ink: "#f4f4f5", muted: "#a1a1aa", paper: "#18181b", tint: "#27272a", canvas: "#0f0f11", line: "#3f3f46"},
  fonts: {heading: "Helvetica", body: "Helvetica"},
  headingWeight: 700,
  sizes: {h1: 34, h2: 24, h3: 19, body: 16},
  button: {radius: 6, size: 16, padV: 13, padH: 24},
  padX: 40
}

export const COLOR_ROLES = [["primary", "Primary"], ["accent", "Accent"], ["ink", "Text"], ["muted", "Quiet text"], ["paper", "Paper"], ["tint", "Tint"], ["canvas", "Behind the email"], ["line", "Lines"]]

export const FONTS = {
  "Young Serif": "Georgia, 'Times New Roman', serif",
  "Figtree": "Helvetica, Arial, sans-serif",
  "Georgia": "'Times New Roman', serif",
  "Helvetica": "Arial, sans-serif",
  "Courier New": "Courier, monospace"
}
const WEB = {"Young Serif": "Young+Serif", "Figtree": "Figtree:wght@400;600;700"}
export const fontStack = (name) => `${/\s/.test(name) ? `'${name}'` : name}, ${FONTS[name] || "Arial, sans-serif"}`
export const fontLinks = (brand) => [...new Set(Object.values(brand.fonts))].filter((f) => WEB[f])
  .map((f) => `<mj-font name="${f}" href="https://fonts.googleapis.com/css2?family=${WEB[f]}&amp;display=swap" />`).join("")

const lum = (hex) => {
  const h = hex.length === 4 ? "#" + [...hex.slice(1)].map((x) => x + x).join("") : hex
  const v = [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((x) => x <= 0.03928 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4)
  return 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
}
export const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05) }
export const isDark = (hex) => lum(hex) < 0.2125

// Mix two hex colors. Used to derive a dark value when a role is changed.
const mix = (a, b, t) => "#" + [1, 3, 5].map((i) => Math.round(parseInt(a.slice(i, i + 2), 16) * (1 - t) + parseInt(b.slice(i, i + 2), 16) * t).toString(16).padStart(2, "0")).join("")
export function darkFor(role, hex, brand) {
  if (["paper", "tint", "canvas"].includes(role)) return brand.dark[role]
  let out = hex, t = 0
  while (contrast(out, brand.dark.paper) < 5.5 && t < 1) { t += 0.1; out = mix(hex, "#ffffff", t) }
  return out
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
// The text role that reads on a given fill. A custom hex fill does not change
// in dark mode, so its text must not either.
export function textOn(brand, fill) {
  if (fill === "on") return "deep"
  const deep = isDark(roleHex(brand, fill))
  if (fill.startsWith("#")) return deep ? "on" : contrast(brand.colors.ink, fill) >= 4.5 ? brand.colors.ink : brand.dark.canvas
  const reads = contrast(brand.colors.ink, roleHex(brand, fill)) >= 4.5
  // An email restyled for night has light text of its own on dark paper.
  if (deep) return ["paper", "tint", "canvas"].includes(fill) && reads ? "ink" : "on"
  return reads ? "ink" : brand.dark.canvas
}
const shows = (brand, role, bg, need) => contrast(roleHex(brand, role), roleHex(brand, bg)) >= need
export const linkOn = (brand, bg) => textOn(brand, bg) === "ink" && bg !== "accent" && shows(brand, "primary", bg, 4.5) ? "primary" : textOn(brand, bg)
export const quietOn = (brand, bg) => textOn(brand, bg) === "ink" && bg !== "accent" && shows(brand, "muted", bg, 4.5) ? "muted" : textOn(brand, bg)
export function buttonOn(brand, bg, {fill, variant}) {
  fill ||= !isDark(roleHex(brand, bg)) ? bg === "accent" ? "ink" : "primary" : textOn(brand, bg) === "ink" && shows(brand, "primary", bg, 4.5) ? "primary" : "on"
  if (variant === "outline") return {fill, label: fill}
  // A light button keeps its own color in dark mode, instead of turning to mud.
  if (fill !== "on" && !isDark(roleHex(brand, fill))) fill = roleHex(brand, fill)
  return {fill, label: textOn(brand, fill)}
}
