// The document and the only ways to change it. People and agents send the same
// operations through `apply`, so both get the same validation and the same undo.
import {BLOCKS, FRAME, fieldsOf, newId} from "./registry.js"
import {clean, inlineMarkup, plain, withoutTags} from "./markup.js"
import {FONTS} from "./brand.js"

export const VERSION = 1
const MAX_BYTES = 500_000, MAX_BLOCKS = 300, MAX_TEXT = 50_000
const ID = /^[a-z0-9][a-z0-9_]{1,23}$/i
const HEX = /^#[0-9a-f]{6}$/i
const ROLES = ["primary", "accent", "ink", "muted", "paper", "tint", "canvas", "line"]
// An address starting https://, or a merge tag that holds one. Tags may hold spaces and quotes.
const imageOk = (v) => typeof v === "string" && /^(https:\/\/[^\s"<>]|\{[{%])/i.test(v) && !/[\s"<>]/.test(withoutTags(v))
// Is an address made up per person, and does it say which site it goes to?
export const hasTag = (v) => /\{[{%]|%7B%7B/i.test(v)
export const fixedSite = (v) => /^https:\/\/[^/?#\\\s"<>{}%&@]+\//i.test(v)
export const ANY_SITE = "The address comes from each subscriber’s details, so it can be on any site."
const URL_OK = /^(https?:\/\/|mailto:|tel:|sms:|\{[{%])/i

export class InvalidEdit extends Error {
  constructor(errors) { super(errors.map((e) => `${e.path}: ${e.message}`).join("\n")); this.errors = errors }
}

export function* walk(blocks, parent = null) {
  for (let i = 0; i < blocks.length; i++) {
    const block = blocks[i]
    yield {block, list: blocks, index: i, parent}
    if (block.columns) for (let c = 0; c < block.columns.length; c++) yield* walk(block.columns[c], {block, column: c})
  }
}
export const find = (doc, id) => { for (const hit of walk(doc.blocks)) if (hit.block.id === id) return hit; return null }

function checkValue(field, value, path, errors) {
  const bad = (message) => errors.push({path, message})
  if (value === null || value === undefined) return bad("can't be empty. Leave it out instead")
  switch (field.type) {
    case "number":
      if (typeof value !== "number" || Number.isNaN(value)) bad(`must be a number, got ${JSON.stringify(value)}`)
      else if (value < field.min || value > field.max) bad(`must be between ${field.min} and ${field.max}${field.unit}, got ${value}`)
      break
    case "seg": if (!field.options.some(([v]) => v === value)) bad(`must be one of ${field.options.map(([v]) => v).join(", ")}, got ${JSON.stringify(value)}`); break
    case "toggle": if (typeof value !== "boolean") bad("must be true or false"); break
    case "color": if (!(hexFor(value) || ROLES.includes(value) || (value === "none" && field.allowNone))) bad(`must be a brand color (${ROLES.join(", ")}) or a hex value like #23408e, got ${JSON.stringify(value)}`); break
    case "url": if (typeof value !== "string" || (value !== "" && !URL_OK.test(value))) bad(`must start with https://, mailto: or tel:, got ${JSON.stringify(value)}`); break
    case "image": if (value !== "" && !imageOk(value)) bad(`must be an address starting https://, or a merge tag that holds one, got ${JSON.stringify(value)}`); break
    case "links": if (!Array.isArray(value) || value.length > 12 || value.some((l) => !Array.isArray(l) || l.length !== 2 || typeof l[0] !== "string" || !(typeof l[1] === "string" && URL_OK.test(l[1])))) bad("must be a list of up to 12 [label, address], each address starting https://, mailto: or tel:"); break
    default:
      if (typeof value !== "string") bad("must be text")
      else if (value.length > MAX_TEXT) bad(`must be under ${MAX_TEXT / 1000} KB with its formatting`)
      else if (field.max && plain(withoutTags(value)).length > field.max) bad(`must be ${field.max} characters or fewer, not counting merge tags, got ${plain(withoutTags(value)).length}`)
  }
}

const isMap = (x) => !!x && typeof x === "object" && !Array.isArray(x)

// Is this shaped like a document at all? Checked first, because everything
// after it walks the blocks. Ids end up in CSS class names, so they are strict.
function shape(doc) {
  const errors = [], bad = (path, message) => errors.push({path, message})
  if (!isMap(doc)) return [{path: "document", message: "must be an object"}]
  if (doc.v !== VERSION) bad("v", `must be ${VERSION}`)
  for (const k of Object.keys(doc)) if (!["v", "theme", "blocks", "meta"].includes(k)) bad(k, "is not part of a document")
  if (!Array.isArray(doc.blocks)) return [...errors, {path: "blocks", message: "must be a list"}]
  if (JSON.stringify(doc).length > MAX_BYTES) return [{path: "document", message: `must be under ${MAX_BYTES / 1000} KB`}]
  let count = 0
  const visit = (block, path, depth) => {
    if (!isMap(block)) return bad(path, "must be a block")
    if (++count > MAX_BLOCKS) return
    if (typeof block.id !== "string" || !ID.test(block.id)) bad(`${path}.id`, "must be 2 to 24 letters, digits or underscores")
    if (typeof block.type !== "string") bad(`${path}.type`, "is missing")
    for (const k of Object.keys(block)) if (!["id", "type", "props", "style", "mobile", "columns"].includes(k)) bad(`${path}.${k}`, "is not part of a block")
    for (const k of ["props", "style"]) if (!isMap(block[k])) bad(`${path}.${k}`, "must be an object")
    if (block.mobile !== undefined && !isMap(block.mobile)) bad(`${path}.mobile`, "must be an object")
    if (block.columns === undefined) return
    if (block.type !== "columns" || depth) return bad(path, depth ? "columns cannot go inside columns" : "only a columns block holds other blocks")
    if (!Array.isArray(block.columns) || !block.columns.every(Array.isArray)) return bad(`${path}.columns`, "must be a list of lists of blocks")
    block.columns.forEach((list, c) => list.forEach((b, i) => visit(b, `${path}.columns[${c}][${i}]`, depth + 1)))
  }
  doc.blocks.forEach((b, i) => visit(b, `blocks[${i}]`, 0))
  if (count > MAX_BLOCKS) bad("blocks", `at most ${MAX_BLOCKS} blocks`)
  return errors
}

const within = (min, max) => (v) => typeof v === "number" && v >= min && v <= max
const hexFor = (v) => typeof v === "string" && HEX.test(v)
const THEME = {
  colors: [ROLES, hexFor, "a hex color like #23408e"], dark: [ROLES, hexFor, "a hex color like #23408e"], darkFill: [ROLES, hexFor, "a hex color like #23408e"],
  fonts: [["heading", "body"], (v) => Object.hasOwn(FONTS, v), `one of ${Object.keys(FONTS).join(", ")}`],
  sizes: [["h1", "h2", "h3", "body"], within(12, 80), "12 to 80"],
  button: [["radius", "size", "padV", "padH"], within(0, 80), "0 to 80"]
}
export function validateTheme(theme, at = "theme") {
  if (theme === undefined) return []
  if (!isMap(theme)) return [{path: at, message: "must be an object"}]
  return Object.entries(theme).flatMap(([group, values]) => {
    if (!Object.hasOwn(THEME, group)) return [{path: `${at}.${group}`, message: `is not a brand setting. Settings: ${Object.keys(THEME).join(", ")}`}]
    if (!isMap(values)) return [{path: `${at}.${group}`, message: "must be an object"}]
    const [keys, ok, takes] = THEME[group]
    return Object.entries(values).flatMap(([k, v]) => !keys.includes(k) ? [{path: `${at}.${group}.${k}`, message: `must be one of ${keys.join(", ")}`}] : ok(v) ? [] : [{path: `${at}.${group}.${k}`, message: `must be ${takes}, got ${JSON.stringify(v)}`}])
  })
}

// The footer holds the address and the unsubscribe link, where people look for
// them. An email without one can be saved, but not sent (checks.js).
function validateFooter(doc) {
  const feet = [...walk(doc.blocks)].filter(({block}) => block.type === "footer"), bad = ({block}, message) => [{path: `footer ${block.id}`, message}]
  const inside = feet.find(({parent}) => parent)
  if (inside) return bad(inside, "The footer goes at the end of the email, outside any columns")
  if (feet.length > 1) return bad(feet[1], `An email has one footer, and this email has it already`)
  return feet.length && doc.blocks.at(-1) !== feet[0].block ? bad(feet[0], "The footer always comes last") : []
}

export function validate(doc) {
  const broken = shape(doc)
  if (broken.length) return broken
  const errors = [...validateTheme(doc.theme), ...validateFooter(doc)], ids = new Set()
  for (const {block, parent} of walk(doc.blocks)) {
    const at = `${block.type || "block"} ${block.id}`
    if (!Object.hasOwn(BLOCKS, block.type)) { errors.push({path: at, message: `unknown block type ${JSON.stringify(block.type)}. Use one of ${Object.keys(BLOCKS).join(", ")}`}); continue }
    if (ids.has(block.id)) errors.push({path: at, message: "id is used twice"})
    ids.add(block.id)
    if (block.type === "columns" && parent) errors.push({path: at, message: "columns cannot go inside columns"})
    if (block.type === "columns" && !(block.columns?.length >= 2 && block.columns.length <= 4)) errors.push({path: at, message: "needs 2 to 4 columns"})
    const fields = fieldsOf(block.type)
    for (const group of ["props", "style"]) for (const [k, v] of Object.entries(block[group] || {})) {
      if (!Object.hasOwn(fields[group], k)) errors.push({path: `${at} ${group}.${k}`, message: `not a setting of ${block.type}. Settings: ${Object.keys(fields[group]).join(", ")}`})
      else checkValue(fields[group][k], v, `${at} ${group}.${k}`, errors)
    }
    for (const [k, field] of Object.entries(fields.props)) if (field.required && !Object.hasOwn(block.props, k)) errors.push({path: `${at} props.${k}`, message: "is missing"})
    for (const [k, v] of Object.entries(block.mobile || {})) {
      if (k === "hidden") {
        if (typeof v !== "boolean") errors.push({path: `${at} mobile.hidden`, message: "must be true or false"})
        // The send check reads the text part, which can't see a phone-only rule.
        else if (v && [block, ...(block.columns || []).flat()].some((b) => b?.type === "footer")) errors.push({path: `${at} mobile.hidden`, message: "can't hide the footer on phones. It holds the unsubscribe link"})
      }
      else if (!Object.hasOwn(fields.style, k) || !fields.style[k].mobile) errors.push({path: `${at} mobile.${k}`, message: "cannot be changed for phones only"})
      else checkValue(fields.style[k], v, `${at} mobile.${k}`, errors)
    }
  }
  return errors
}

// Every piece of text and every address an author wrote, as it goes into the
// email. Rails checks that the merge tags in each one stand on their own.
export function pieces(doc) {
  const out = []
  for (const {block: {id, type, props}} of walk(doc.blocks)) {
    const add = (text) => { if (text) out.push({id, type, text}) }
    for (const [key, field] of Object.entries(BLOCKS[type].content)) {
      const value = props[key]
      if (field.type === "links") (value || []).flat().forEach(add)
      else if (field.type === "richtext") {
        const html = BLOCKS[type].text === "inline" ? inlineMarkup(value) : clean(value); add(html)
        for (const [, href] of html.matchAll(/<a href="([^"]*)"/g)) add(href)
      } else if (typeof value === "string") add(value)
    }
  }
  return out
}

// "after" is resolved as each operation runs, because positions shift inside a batch.
function settle(doc, to = {}) {
  if (!to.after) return to
  const hit = find(doc, to.after)
  if (!hit) throw new InvalidEdit([{path: `after ${to.after}`, message: "not found"}])
  return {parent: hit.parent?.block.id, column: hit.parent?.column, index: hit.index + 1}
}
const listFor = (doc, to) => to?.parent ? find(doc, to.parent)?.block.columns?.[to.column ?? 0] : doc.blocks
const sweep = (o) => { for (const k of Object.keys(o)) if (o[k] === undefined || o[k] === null) delete o[k] }

const OPS = {
  insert(doc, {block, to}) {
    to = settle(doc, to)
    const list = listFor(doc, to)
    if (!list) throw new InvalidEdit([{path: `block ${to.parent}`, message: "not found"}])
    list.splice(Math.min(to.index ?? list.length, list.length), 0, structuredClone(block))
  },
  update(doc, {id, props, style, mobile}) {
    const {block} = need(doc, id)
    Object.assign(block.props, props)
    if (props?.text !== undefined && BLOCKS[block.type].text !== "plain") block.props.text = clean(props.text)
    Object.assign(block.style, style); Object.assign(block.mobile ||= {}, mobile)
    sweep(block.style); sweep(block.mobile)
  },
  remove(doc, {id}) { const {list, index} = need(doc, id); list.splice(index, 1) },
  move(doc, {id, to}) {
    const {block, list, index} = need(doc, id)
    to = settle(doc, to)
    const target = listFor(doc, to)
    if (!target) throw new InvalidEdit([{path: `block ${to.parent}`, message: "not found"}])
    if (to.parent === id) throw new InvalidEdit([{path: `block ${id}`, message: "cannot go inside itself"}])
    const at = Math.min(to.index ?? target.length, target.length)
    list.splice(index, 1)
    target.splice(list === target && at > index ? at - 1 : at, 0, block)
  },
  set(doc, {id, block}) { const {list, index} = need(doc, id); list[index] = structuredClone(block) },
  theme(doc, {patch}) { doc.theme = merge(doc.theme || {}, patch) },
  meta(doc, {patch}) { Object.assign(doc.meta ||= {}, patch) },
  replace(doc, {doc: next}) { for (const k of Object.keys(doc)) delete doc[k]; Object.assign(doc, structuredClone(next)) }
}
function need(doc, id) {
  const hit = find(doc, id)
  if (!hit) throw new InvalidEdit([{path: `block ${id}`, message: "not found. It may have been deleted"}])
  return hit
}
export const merge = (a, b) => {
  const out = {...a}
  for (const [k, v] of Object.entries(b)) {
    if (v === null) delete out[k]
    else out[k] = v && typeof v === "object" && !Array.isArray(v) ? merge(a?.[k] || {}, v) : v
  }
  return out
}

// All or nothing: a bad operation leaves the document as it was.
export function apply(doc, ops) {
  const next = structuredClone(doc)
  for (const op of ops) {
    if (!Object.hasOwn(OPS, op?.op)) throw new InvalidEdit([{path: "op", message: `unknown operation ${JSON.stringify(op?.op)}. Use one of ${Object.keys(OPS).join(", ")}`}])
    OPS[op.op](next, op)
  }
  const errors = validate(next)
  if (errors.length) throw new InvalidEdit(errors)
  return next
}

// Blocks that changed place between two documents: the fewest that explain it.
function movedIds(a, z) {
  const home = (doc) => { const m = new Map(); for (const {block, parent} of walk(doc.blocks)) m.set(block.id, parent ? `${parent.block.id}/${parent.column}` : ""); return m }
  const from = home(a), to = home(z), out = new Set(), lists = {}
  for (const [id, list] of to) { if (!from.has(id)) continue; if (from.get(id) !== list) out.add(id); else (lists[list] ||= []).push(id) }
  const rank = new Map([...from.keys()].map((id, i) => [id, i]))
  for (const ids of Object.values(lists)) {
    // Longest run still in the old order stays; the rest moved.
    const best = ids.map((id) => [id])
    for (let i = 0; i < ids.length; i++) for (let j = 0; j < i; j++) if (rank.get(ids[j]) < rank.get(ids[i]) && best[j].length >= best[i].length) best[i] = [...best[j], ids[i]]
    const stay = new Set(best.reduce((x, y) => y.length > x.length ? y : x, []))
    for (const id of ids) if (!stay.has(id)) out.add(id)
  }
  return out
}
// Where a block sat in `a`, said in terms of what is around it in `now`.
function spot(a, now, hit) {
  if (hit.block.type === "footer") return {}
  const before = hit.list.slice(0, hit.index).findLast((b) => { const n = find(now, b.id); return n && n.parent?.block.id === hit.parent?.block.id && n.parent?.column === hit.parent?.column })
  return before ? {after: before.id} : {parent: hit.parent?.block.id, column: hit.parent?.column, index: 0}
}

// The same blocks in `n` columns. Anything in a column that goes lands in the last one.
const fold = (columns, n) => Array.from({length: n}, (_, c) => c < n - 1 ? columns[c] || [] : columns.slice(c).flat())

export const copy = (block) => {
  const b = structuredClone(block)
  for (const hit of walk([b])) hit.block.id = newId()
  return b
}

const canon = (value) => JSON.stringify(value, (_, v) => v && typeof v === "object" && !Array.isArray(v) ? Object.fromEntries(Object.entries(v).sort(([a], [b]) => a < b ? -1 : 1)) : v)
export const same = (a, b) => canon(a) === canon(b)

// The settings in `now` after the change from `from` to `to`. A setting that
// someone else changed since stays theirs, and `clash` says there was one.
function blend(from = {}, to = {}, now = {}) {
  const out = {...now}, plain = (v) => v && typeof v === "object" && !Array.isArray(v); let clash = false
  for (const k of new Set([...Object.keys(from), ...Object.keys(to)])) {
    if (same(from[k], to[k])) continue
    if ([from[k], to[k], now[k]].every((v) => v === undefined || plain(v))) {
      const inner = blend(from[k], to[k], now[k]); clash ||= inner.clash
      if (Object.keys(inner.out).length) out[k] = inner.out; else delete out[k]
    } else if (same(now[k], from[k])) { if (to[k] === undefined) delete out[k]; else out[k] = to[k] }
    else if (!same(now[k], to[k])) clash = true
  }
  return {out, clash}
}

// Makes the change from `from` to `to` in `now`, a later version of `from`.
// What was changed in `now` too is left as it is there. `kept` names those:
// block ids, "look", "subject" and "preheader".
export function carry(from, to, now) {
  if (same(now, from)) return {doc: to, kept: [], changes: same(from, to) ? 0 : 1}
  const kept = [], shallow = (b) => b && canon({...b, columns: b.columns?.length}); let changes = 0
  const moved = movedIds(to, from), all = [...walk(to.blocks), ...walk(from.blocks)].map((h) => h.block)
  // A footer that goes makes way for the other one first.
  const ids = new Set([...all.filter((b) => b.type === "footer" && !find(to, b.id)), ...all].map((b) => b.id))
  for (const id of ids) {
    const next = find(to, id), then = find(from, id), cur = find(now, id)
    const edited = shallow(next?.block) !== shallow(then?.block) && shallow(cur?.block) !== shallow(next?.block)
    if (!edited && !moved.has(id)) continue
    if (edited && shallow(cur?.block) !== shallow(then?.block)) { if (next || cur) kept.push(id); continue }
    if (!cur && next && then) continue
    // Never take out columns that now hold something of someone else's.
    if (!next && cur.block.columns?.flat().some((b) => canon(b) !== canon(find(from, b.id)?.block))) { kept.push(id); continue }
    const step = []
    if (!next) step.push({op: "remove", id})
    else if (!then) step.push({op: "insert", block: next.block.columns ? {...next.block, columns: next.block.columns.map(() => [])} : next.block, to: spot(to, now, next)})
    else {
      if (edited) step.push({op: "set", id, block: next.block.columns ? {...next.block, columns: fold(cur.block.columns, next.block.columns.length)} : next.block})
      if (moved.has(id)) step.push({op: "move", id, to: spot(to, now, next)})
    }
    try { now = apply(now, step); changes++ } catch (e) { if (!(e instanceof InvalidEdit)) throw e; kept.push(id) }
  }
  const look = blend(from.theme, to.theme, now.theme), was = now
  if (look.clash) kept.push("look")
  if (!same(look.out, now.theme || {})) now = {...now, theme: look.out}
  for (const k of ["subject", "preheader"]) {
    const [a, b, c] = [from, to, now].map((d) => d.meta?.[k] || "")
    if (a === b || b === c) continue
    if (a === c) now = {...now, meta: {...now.meta, [k]: b}}; else kept.push(k)
  }
  if (now !== was) changes++
  return {doc: now, kept, changes}
}

// One history for typing, dragging, settings and agent edits. Each entry is a
// whole document, so undo can never half-apply.
export class History {
  constructor(doc, label = "Opened the draft") { this.entries = [{doc, label, by: "you", at: Date.now()}]; this.index = 0 }
  get doc() { return this.entries[this.index].doc }
  get canUndo() { return this.index > 0 }
  get canRedo() { return this.index < this.entries.length - 1 }
  commit(ops, {label = "Edit", by = "you", merge: key = null, run = null} = {}) {
    const doc = apply(this.doc, ops), top = this.entries[this.index], now = Date.now()
    const joins = run ? top.run === run && this.index === this.entries.length - 1 : key && top.key === key && this.index === this.entries.length - 1 && now - top.at < 1200
    this.entries.length = this.index + 1
    if (joins) Object.assign(top, {doc, at: now, ...(run ? {label} : {})})
    else { this.entries.push({doc, label, by, at: now, key, run}); this.index++ }
    return doc
  }
  seal() { this.entries[this.index].key = null }
  undo() { if (this.canUndo) this.index--; return this.doc }
  redo() { if (this.canRedo) this.index++; return this.doc }
  // Takes back one agent run even after the person edited in between. Blocks the
  // person changed since are left alone, and their ids are returned.
  undoRun(run) {
    const last = this.entries.findLastIndex((e, i) => i <= this.index && e.run === run)
    if (last < 0) return {kept: []}
    if (last === this.index && this.entries[last - 1] && this.entries.filter((e) => e.run === run).length === 1) { this.index--; return {kept: []} }
    const kept = []
    let now = this.doc, changes = 0
    for (let i = last; i > 0; i--) {
      if (this.entries[i].run !== run) continue
      const step = carry(this.entries[i].doc, this.entries[i - 1].doc, now)
      now = step.doc; kept.push(...step.kept); changes += step.changes
    }
    for (const e of this.entries) if (e.run === run) e.run = null
    if (changes) this.commit([{op: "replace", doc: now}], {label: "Undid the agent’s work, kept yours"})
    return {kept: [...new Set(kept)]}
  }
  restore(i) { const e = this.entries[i]; return this.commit([{op: "replace", doc: e.doc}], {label: `Went back to “${e.label}”`}) }
}
