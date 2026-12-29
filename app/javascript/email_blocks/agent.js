// How an agent changes an email. It sends the same operations as the editor,
// with friendlier positions and stricter limits, and gets told exactly what was
// wrong when one is refused. No model and no network in here: the MCP tools and
// the in-app agent both come through this file.
import {apply, find, fixedSite, hasTag, merge, walk, InvalidEdit} from "./document.js"
import {BLOCKS, FRAME, make} from "./registry.js"
import {brandFor, resolve} from "./compile.js"
import {COLOR_ROLES, FONTS, recolor} from "./brand.js"
import {clean} from "./markup.js"

export const AGENT_OPS = ["insert", "update", "remove", "move", "theme", "meta"]
const MAX_OPS = 60
const HEX = /^#[0-9a-f]{6}$/i
const ROLES = COLOR_ROLES.map(([role]) => role)

const bad = (path, message) => new InvalidEdit([{path, message}])
const isMap = (x) => !!x && typeof x === "object" && !Array.isArray(x)
const list = (words) => words.join(", ")

// Applies the operations in order. All of them happen, or none do. `doc` carries
// the subject and preheader as `meta`, like in the editor.
export function edit(doc, ops, kit) {
  if (!Array.isArray(ops) || !ops.length) throw bad("ops", "must be a list with at least one operation")
  if (ops.length > MAX_OPS) throw bad("ops", `at most ${MAX_OPS} operations at a time`)
  const touched = new Set()
  let next = doc
  ops.forEach((raw, i) => {
    const op = prepare(next, raw, `ops[${i}]`, kit)
    try { next = apply(next, [op]) } catch (e) {
      if (!(e instanceof InvalidEdit)) throw e
      throw new InvalidEdit(e.errors.map((x) => ({...x, path: `ops[${i}] ${x.path}`})))
    }
    touched.add(op.block?.id || op.id || op.op)
  })
  if (hasFooter(doc) && !hasFooter(next)) throw bad("footer", "must stay. It holds the address and the unsubscribe link, which the law requires")
  checkPictures(next, doc)
  return {doc: next, touched: [...touched]}
}

// A new email from a list of blocks, with a footer if it has none.
export function start(blocks) {
  if (!Array.isArray(blocks) || !blocks.length) throw bad("blocks", "must be a list with at least one block")
  const doc = {v: 1, theme: {}, blocks: blocks.map((b, i) => build(b, `blocks[${i}]`))}
  if (!hasFooter(doc)) doc.blocks.push(make("footer"))
  checkPictures(doc)
  return apply(doc, [])
}

// People can read which site a picture comes from only when it is written out.
// Addresses already in the email can stay and be copied.
function checkPictures(doc, before = {blocks: []}) {
  const had = new Set([...walk(before.blocks)].map(({block}) => block.props?.src))
  for (const {block} of walk(doc.blocks)) {
    const src = block.type === "image" && block.props?.src
    if (typeof src === "string" && hasTag(src) && !fixedSite(src) && !had.has(src)) throw bad(`image ${block.id} props.src`, `can have a merge tag only after a fixed site, such as https://cdn.example/{{ photo }}, got ${JSON.stringify(src)}. A person can put in any other address in the editor`)
  }
}

const hasFooter = (doc) => [...walk(doc.blocks)].some(({block}) => block.type === "footer")

function prepare(doc, op, at, kit) {
  if (!isMap(op)) throw bad(at, "must be an object")
  if (!AGENT_OPS.includes(op.op)) throw bad(`${at}.op`, `must be one of ${list(AGENT_OPS)}, got ${JSON.stringify(op.op)}`)
  const takes = {insert: ["block", "after", "into", "index"], move: ["id", "after", "into", "index"], update: ["id", "props", "style", "mobile"], remove: ["id"], theme: ["patch"], meta: ["patch"]}[op.op]
  const odd = Object.keys(op).filter((k) => k !== "op" && !takes.includes(k))
  if (odd.length) throw bad(at, `${op.op} doesn't take ${list(odd)}. It takes ${list(takes)}`)

  if (op.op === "insert") return {op: "insert", block: build(op.block, `${at}.block`), to: place(doc, op, at)}
  if (op.op === "theme") return {op: "theme", patch: restyle(op.patch, brandFor(kit, doc), `${at}.patch`)}
  if (op.op === "meta") {
    if (!isMap(op.patch) || !Object.entries(op.patch).every(([k, v]) => ["subject", "preheader"].includes(k) && typeof v === "string")) throw bad(`${at}.patch`, "takes subject and preheader, both text")
    return {op: "meta", patch: op.patch}
  }
  if (!find(doc, op.id)) throw bad(`${at}.id`, `no block ${JSON.stringify(op.id)}. The blocks are ${list([...walk(doc.blocks)].map((h) => h.block.id))}`)
  if (op.op === "remove") return {op: "remove", id: op.id}
  if (op.op === "move") return {op: "move", id: op.id, to: place(doc, op, at)}

  const groups = ["props", "style", "mobile"].filter((k) => op[k] !== undefined)
  if (!groups.length) throw bad(at, "an update needs props, style or mobile")
  for (const k of groups) if (!isMap(op[k])) throw bad(`${at}.${k}`, "must be an object")
  return {op: "update", id: op.id, props: op.props, style: op.style, mobile: op.mobile}
}

// "after" a block, "into" a column, or an index from the top. With none of
// them, a block goes above the social links and footer that end the email.
function place(doc, op, at) {
  if (["after", "into", "index"].filter((k) => op[k] !== undefined).length > 1) throw bad(at, "takes one of after, into or index")
  if (op.after !== undefined) {
    if (!find(doc, op.after)) throw bad(`${at}.after`, `no block ${JSON.stringify(op.after)}`)
    return {after: op.after}
  }
  if (op.into !== undefined) {
    const {id, column = 0, index} = isMap(op.into) ? op.into : {}
    if (!Array.isArray(find(doc, id)?.block.columns?.[column])) throw bad(`${at}.into`, "needs the id of a columns block and a column number starting at 0")
    return {parent: id, column, ...position(index, `${at}.into.index`)}
  }
  if (op.index !== undefined) return position(op.index, `${at}.index`)
  if (op.block?.type === "footer") return {}
  const end = doc.blocks.findIndex((b) => ["social", "footer"].includes(b.type))
  return end < 0 ? {} : {index: end}
}
function position(index, at) {
  if (index === undefined) return {}
  if (!Number.isInteger(index) || index < 0) throw bad(at, "must be a whole number, 0 for the first place")
  return {index}
}

function build(raw, at, inside = false) {
  if (!isMap(raw) || !Object.hasOwn(BLOCKS, raw.type)) throw bad(`${at}.type`, `must be one of ${list(Object.keys(BLOCKS))}, got ${JSON.stringify(raw?.type)}`)
  for (const k of Object.keys(raw)) if (!["id", "type", "props", "style", "mobile", "columns"].includes(k)) throw bad(`${at}.${k}`, "is not part of a block. A block is {id, type, props, style, mobile}, plus columns for a columns block")
  for (const k of ["props", "style", "mobile"]) if (raw[k] !== undefined && !isMap(raw[k])) throw bad(`${at}.${k}`, "must be an object")
  if (inside && raw.type === "columns") throw bad(at, "columns cannot go inside columns")
  if (raw.columns !== undefined && raw.type !== "columns") throw bad(`${at}.columns`, "only a columns block holds other blocks")

  const b = make(raw.type, {...raw.props}, {...raw.style}, {...raw.mobile})
  if (raw.id !== undefined) b.id = raw.id
  if (typeof b.props.text === "string" && BLOCKS[raw.type].text !== "plain") b.props.text = clean(b.props.text)
  if (raw.type === "columns") {
    if (!Array.isArray(raw.columns) || !raw.columns.every(Array.isArray)) throw bad(`${at}.columns`, "must be a list of 2 to 4 lists of blocks")
    b.columns = raw.columns.map((blocks, c) => blocks.map((x, j) => build(x, `${at}.columns[${c}][${j}]`, true)))
  }
  return b
}

const LOOK = {
  colors: [ROLES, (v) => typeof v === "string" && HEX.test(v), "a hex color like #23408e"],
  fonts: [["heading", "body"], (v) => Object.hasOwn(FONTS, v), `one of ${list(Object.keys(FONTS))}`],
  sizes: [["h1", "h2", "h3", "body"], (v) => v >= 12 && v <= 80, "12 to 80"],
  button: [["radius", "size", "padV", "padH"], (v) => v >= 0 && v <= 80, "0 to 80"]
}
// A change to colors, fonts, sizes or buttons, as a change to a look. A color
// brings its dark-mode values along, as in the brand panel. null goes back.
export function restyle(patch, brand, at = "look") {
  if (!isMap(patch) || !Object.keys(patch).length) throw bad(at, `takes ${list(Object.keys(LOOK))}`)
  const {colors = {}, ...out} = patch
  for (const [group, values] of Object.entries(patch)) {
    if (!Object.hasOwn(LOOK, group)) throw bad(`${at}.${group}`, `is not a brand setting. Settings: ${list(Object.keys(LOOK))}`)
    if (!isMap(values)) throw bad(`${at}.${group}`, "must be an object")
    const [keys, ok, takes] = LOOK[group]
    for (const [k, v] of Object.entries(values)) {
      if (!keys.includes(k)) throw bad(`${at}.${group}.${k}`, `must be one of ${list(keys)}`)
      if (v !== null && !ok(v)) throw bad(`${at}.${group}.${k}`, `must be ${takes}, got ${JSON.stringify(v)}`)
    }
  }
  // The text color first: the others are judged against it.
  let change = out
  for (const role of Object.keys(colors).sort((a, b) => (b === "ink") - (a === "ink"))) {
    const one = colors[role] === null ? {colors: {[role]: null}, dark: {[role]: null}, darkFill: {[role]: null}} : recolor(role, colors[role], brand)
    for (const [group, values] of Object.entries(one)) change = {...change, [group]: {...change[group], ...values}}
    if (colors[role] !== null) brand = merge(brand, one)
  }
  return change
}

/* ---------- What each block is for: sent only when an agent asks ---------- */

const ADVICE = {
  logo: "One at the top. It shows the logo from the brand kit, or the brand's name.",
  heading: "One level 1 heading per email, under about eight words, saying the news itself. Level 2 opens a section. Level 3 is for columns.",
  text: "Two or three short paragraphs at most between other blocks. Write <p>…</p>. Allowed tags: p strong em u a ul ol li br.",
  image: "alt says what is in the picture. An edge-to-edge photo needs bleed true with padTop and padBottom 0. Never put words in an image. A picture from an address the team hasn't used before waits: it shows as a gray box, and the email can't be sent, until a person chooses Use it in the editor. A merge tag goes only after a fixed site, such as https://cdn.example/{{ photo }}, and no assign, capture or for in the email may set its name. Tell them. You can't do it for them.",
  button: "The label says what happens next. One main button per email; use variant outline for a second. href must be an address the person gave or one already in the email. If you don't know it, leave it \"\" and tell the person.",
  columns: "Holds other blocks, one level deep. The number of columns is fixed once made: to change it, insert a new columns block and remove the old one. Never leave a column empty. stack keep holds columns side by side on phones, right for a pair of small photos. Form: {type: 'columns', columns: [[block, …], [block, …]]}. Give the columns block the space above and below; the first and last block of a column sit flush. Three photos want gap 16; a photo beside words wants gap 32 and valign middle.",
  quote: "Only words a real person said. Never invent one. On a primary background give it 48 above and below.",
  divider: "Use rarely. Space and background color separate sections better.",
  social: "Links as [[label, address], …].",
  footer: "Always last. It carries the postal address and unsubscribe link, required by law. It can't be removed."
}
const describe = (f) => ({
  number: () => `number ${f.min} to ${f.max}${f.unit}`,
  seg: () => f.options.map(([v]) => JSON.stringify(v)).join(" | "),
  toggle: () => "true | false",
  color: () => `${list(ROLES)}, or a hex color${f.allowNone ? ", or \"none\"" : ""}`,
  url: () => "address starting https://, mailto: or tel:",
  image: () => "address of a picture, starting https://",
  links: () => "[[label, address], …]"
})[f.type]?.() || `text${f.max ? `, up to ${f.max} characters` : ""}`

export function guide(types, kit) {
  const wrong = types.filter((t) => !Object.hasOwn(BLOCKS, t))
  if (wrong.length) throw bad("types", `no block type ${list(wrong)}. Types: ${list(Object.keys(BLOCKS))}`)
  const settings = (fields, phone) => Object.fromEntries(Object.entries(fields).map(([k, f]) => [k, describe(f) + (phone && f.mobile ? " (also in mobile)" : "")]))
  return {
    every_block: {style: settings(FRAME, true), mobile: "The settings marked \"also in mobile\", for phones only, plus hidden true | false.", note: "bg paints the full width. Neighbors with the same bg read as one section. Text, link and button colors follow bg by themselves and stay readable."},
    blocks: Object.fromEntries(types.map((t) => [t, {use: ADVICE[t], props: settings(BLOCKS[t].content), style: settings(BLOCKS[t].style, true), starts_as: resolve({type: t, props: BLOCKS[t].defaults.props, style: {}}, kit)}]))
  }
}
