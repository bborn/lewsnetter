// Escapes a value for use in HTML text or inside a quoted attribute.
// Unlike a div's textContent/innerHTML round trip, this also covers quotes.
const ENTITIES = {
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
  "`": "&#96;"
}

export function escapeHtml(value) {
  if (value == null) return ""
  return String(value).replace(/[&<>"'`]/g, (c) => ENTITIES[c])
}
