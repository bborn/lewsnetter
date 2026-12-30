// Everything the editor knows and can do, with no React in it. Components read
// `editor.state` and call these methods; each change makes a new state object.
//
// The document lives in `history`. While it is open here it also carries the
// subject and preview text (`doc.meta`), so undo covers them; they are saved in
// columns of their own.
import {BLOCKS, make} from "../email_blocks/registry.js"
import {History, InvalidEdit, carry, copy, find, merge, same, walk} from "../email_blocks/document.js"
import {toHtml, brandFor, kitFrom} from "../email_blocks/compile.js"
import {recolor} from "../email_blocks/brand.js"
import {check} from "../email_blocks/checks.js"
import {reads} from "../email_blocks/markup.js"
import {Autosave} from "./autosave.js"
import {Agent} from "./agent.js"
import {Canvas} from "./canvas.js"
import {prepare} from "./images.js"

const SMALL = "(max-width: 859px)"
const csrf = (root = document) => root.querySelector("meta[name=csrf-token]")?.content || ""
const opened = ({subject, preheader, body_blocks}) => ({...body_blocks, meta: {subject, preheader}})
const saveable = ({meta, ...body_blocks}) => ({subject: meta.subject || "", preheader: meta.preheader || "", body_blocks})
const calm = () => matchMedia("(prefers-reduced-motion: reduce)").matches
const tagsIn = (doc) => [...JSON.stringify(doc).matchAll(/\{\{\s*([\w.]+)/g)].map((m) => m[1])
const lower = (s) => s.charAt(0).toLowerCase() + s.slice(1)

// Small choices about the page itself, kept in this browser.
const remembered = (key) => { try { return localStorage.getItem(`email-editor-${key}`) } catch { return null } }
const remember = (key, value) => { try { localStorage.setItem(`email-editor-${key}`, value) } catch {} }

export const nameOf = (block) => block.type === "heading" && reads(block.props.text) ? `“${reads(block.props.text).slice(0, 26)}”` : BLOCKS[block.type].label.toLowerCase()

export class Editor {
  constructor(page, mjml, cable = null) {
    this.page = page; this.mjml = mjml; this.urls = page.urls
    this.brand = kitFrom(page.brand)
    this.history = new History(opened(page.email))
    this.listeners = new Set()
    const small = matchMedia(SMALL)
    this.state = {
      selected: null, hovered: null, person: page.people[0], phone: small.matches, small: small.matches, dark: false, noImages: false, similarFonts: false,
      left: "add", chat: page.agent.ready && remembered("chat") !== "closed", also: [], line: null, sheet: null, html: "", issues: [], images: page.images, uploading: 0,
      save: {status: "saved"}, conflict: null, offSchedule: null, pop: null, toast: null, review: false, dragging: null, moved: 0, touched: []
    }
    this.canvas = new Canvas(this, mjml)
    this.autosave = new Autosave({
      url: page.urls.save, token: csrf(), revision: page.email.revision,
      content: () => saveable(this.doc), takeIn: (newer) => this.takeIn(newer),
      onReply: (reply) => this.planned(reply),
      onStatus: (status, detail) => this.update({save: {status, ...detail}, conflict: status === "conflict" ? detail : null}),
      reloadToken: async () => { const reply = await fetch(location.href, {credentials: "same-origin"}); return reply.redirected ? null : csrf(new DOMParser().parseFromString(await reply.text(), "text/html")) }
    })
    this.agent = new Agent(this, cable)
    small.addEventListener("change", () => { this.update({small: small.matches, phone: small.matches, sheet: null, pop: null}); this.canvas.draw() })
    addEventListener("keydown", (e) => this.key(e))
    addEventListener("resize", () => { this.closePop(); this.moved() })
    addEventListener("online", () => this.autosave.flush())
    addEventListener("beforeunload", (e) => { if (this.autosave.pending) { this.autosave.flush(); e.preventDefault() } })
    document.addEventListener("visibilitychange", () => { if (document.hidden) this.autosave.flush() })
    this.measure()
  }

  /* ---------- State ---------- */

  subscribe = (listener) => { this.listeners.add(listener); return () => this.listeners.delete(listener) }
  snapshot = () => this.state
  update(patch) { this.state = {...this.state, ...patch}; for (const listener of this.listeners) listener() }
  // Something in the email changed size or place, so the outlines have to follow.
  moved() { this.update({moved: this.state.moved + 1}) }

  get doc() { return this.history.doc }
  get body() { return this.doc.blocks.filter((b) => b.type !== "footer") }
  get look() { return brandFor(this.brand, this.doc) }
  get hit() { return this.state.selected ? find(this.doc, this.state.selected) : null }
  get brandUnset() { return !!this.urls.brand && this.page.kit.lock_version == null }
  // What was missing may have been done in another tab by now.
  openReview() { this.update({review: true, pop: null}); if (this.page.setup.steps.length || this.stops.some((i) => i.title === "No postal address")) this.refreshBrand() }
  get stops() { return this.state.issues.filter((i) => i.level === "stop") }

  say(text, action = null, run = null) {
    clearTimeout(this.toastTimer)
    this.update({toast: {text, action, run}})
    this.toastTimer = setTimeout(() => this.update({toast: null}), action ? 6000 : 3200)
  }

  /* ---------- Changing the document ---------- */

  edit(ops, {label, merge = null, typing = false} = {}) {
    try { this.history.commit(ops, {label, merge}) } catch (e) {
      if (!(e instanceof InvalidEdit)) throw e
      this.say(e.errors[0].message.replace(/^must/, "That must")); this.canvas.draw()
      return false
    }
    this.changed({typing}); return true
  }

  changed({typing = false} = {}) { this.autosave.change(); this.redraw({typing}) }
  redraw({typing = false} = {}) {
    if (this.state.selected && !find(this.doc, this.state.selected)) this.state.selected = null
    if (this.state.also.some((id) => !find(this.doc, id))) this.state.also = this.state.also.filter((id) => find(this.doc, id))
    if (typing) this.canvas.fit(); else this.canvas.draw()
    clearTimeout(this.measureTimer); this.measureTimer = setTimeout(() => this.measure(), 200)
    this.moved()
  }

  // Size and checks come from the email as it is sent, without the editor's marks.
  async measure() {
    const {doc} = this, {html} = await toHtml(this.mjml, doc, this.brand)
    if (tagsIn(doc).some((name) => !this.page.tags.includes(name))) this.details()
    if (doc === this.doc) this.update({html, issues: check(doc, this.brand, html)})
  }

  // The page starts with only the details this email uses. The rest are fetched
  // once, when someone opens the list of them or types a tag for a new one.
  details() {
    return this.loadingDetails ||= fetch(this.urls.people, {credentials: "same-origin", headers: {Accept: "application/json"}})
      .then((reply) => reply.ok ? reply.json() : Promise.reject(new Error(`people: ${reply.status}`)))
      .then(({people}) => {
        const at = this.page.people.indexOf(this.state.person)
        this.page.people = people; this.update({person: people[at] || people[0]})
        return this.canvas.draw()
      }).catch(() => { this.loadingDetails = null })
  }

  step(which) {
    this.history.seal()
    if (!(which === "undo" ? this.history.canUndo : this.history.canRedo)) return
    const entry = this.history.entries[this.history.index + (which === "undo" ? 0 : 1)], {label} = entry
    if (entry.by === "agent") which === "undo" ? this.agent.tookBack([entry]) : this.agent.putBack(entry)
    this.history[which](); this.changed(); this.say(`${which === "undo" ? "Undid" : "Redid"}: ${lower(label)}`)
  }
  restore(index) { this.agent.tookBack(this.history.entries.slice(index + 1, this.history.index + 1)); this.history.restore(index); this.changed() }

  /* ---------- Changes from somewhere else ---------- */

  // Works a newer version of the email into this one, so an agent and a person
  // can both be at it. False when someone changed the same things in both.
  // An agent never wins from the person who is here.
  takeIn({email, agent, by}, {label, run = null} = {}) {
    const to = opened(email), {doc, kept} = carry(opened(this.autosave.base), to, this.doc)
    if (kept.length && !agent) return false
    const was = this.doc
    if (!same(doc, was)) {
      this.history.seal()
      try { this.history.commit([{op: "replace", doc}], {label: label || (agent ? "An agent changed the email" : `${by || "Someone else"} changed the email`), by: agent ? "agent" : "someone", run}) } catch (e) { if (e instanceof InvalidEdit) return false; throw e }
      this.redraw(); this.point(was, doc)
      if (!run && !kept.length) this.say(agent ? "An agent changed this email. Its changes are in." : `${by === "you" ? "You" : by || "Someone else"} changed this email somewhere else. The changes are in.`)
    }
    if (kept.length) this.say("An agent changed something you changed too. Yours stayed.")
    this.autosave.adopt(email, !same(saveable(this.doc), saveable(to)))
    return true
  }
  // There is a newer version: an agent said so, or the connection was gone for a
  // while. A person may have changed it too since the version on this page. Then
  // it isn't undone as the agent's turn, and where both changed the same thing
  // this asks, like a save does.
  newer({revision, label, turn}) {
    return this.autosave.alone(async () => {
      if (revision === this.autosave.revision) return
      const reply = await this.saved(); if (!reply || reply.email.revision === this.autosave.revision) return
      const {email, agent, by} = reply
      if (this.takeIn({email, agent, by}, agent ? {label, run: turn} : {})) return this.autosave.say(this.autosave.dirty ? "saving" : "saved")
      this.autosave.dirty = true; this.autosave.say("conflict", {email, by})
    })
  }
  saved() { return fetch(`${this.urls.email}?since=${this.autosave.revision}`, {credentials: "same-origin", headers: {Accept: "application/json"}}).then((r) => r.ok ? r.json() : null).catch(() => null) }
  async refreshBrand() {
    const reply = await this.saved(); if (!reply) return
    this.page.setup = reply.setup; this.page.from = reply.from; this.page.kit = reply.kit; this.brand = kitFrom(reply.brand); this.canvas.draw(); this.measure()
  }

  // Shows for a moment which blocks changed.
  point(was, doc) {
    const flat = (d) => new Map(walk(d.blocks).map(({block: {columns, ...own}}) => [own.id, own])), before = flat(was)
    const touched = [...flat(doc)].filter(([id, own]) => !same(before.get(id), own)).map(([id]) => id)
    this.update({touched}); clearTimeout(this.pointTimer); this.pointTimer = setTimeout(() => this.update({touched: []}), 2600)
    if (touched[0] && !this.canvas.text?.isFocused) this.reveal(touched[0])
  }

  canUndoTurn(run) { return this.history.entries.some((e, i) => i <= this.history.index && e.run === run) }
  undoTurn(run) {
    this.agent.tookBack(this.history.entries.filter((e, i) => i <= this.history.index && e.run === run))
    this.canvas.stopText(); const {kept} = this.history.undoRun(run); this.changed()
    this.say(kept.length ? "Undone, except for what you changed since" : "Undone")
  }

  openChat({focus = false} = {}) {
    if (!this.page.agent.ready) return
    if (this.state.small) this.update({sheet: "chat"}); else { this.update({chat: true}); remember("chat", "open") }
    if (focus) setTimeout(() => document.getElementById("agent-message")?.focus())
  }
  closeChat() { if (this.state.small) return this.update({sheet: null}); this.update({chat: false}); remember("chat", "closed") }
  // From the box by a block or a line: it goes to the same conversation.
  ask(words) { this.openChat(); this.agent.send(words) }

  // What a request is about: the chosen block and any others added to it, or
  // the subject or preview text.
  get about() { return [this.state.selected, ...this.state.also].filter((id) => id && find(this.doc, id)) }
  aboutLine(line) { this.select(null); this.update({line}) }
  addAbout(id) {
    const {selected, also} = this.state
    if (!selected || id === selected) return this.select(id)
    this.update({also: also.includes(id) ? also.filter((i) => i !== id) : [...also, id]})
  }
  dropAbout(id) {
    const {selected, also} = this.state
    if (id !== selected) return this.update({also: also.filter((i) => i !== id)})
    this.select(also[0] || null); this.update({also: also.slice(1)})
  }

  type(id, text) { this.edit([{op: "update", id, props: {text}}], {label: `Typed in ${nameOf(find(this.doc, id).block)}`, merge: `type-${id}`, typing: true}) }
  setMeta(key, value) { this.edit([{op: "meta", patch: {[key]: value}}], {label: key === "subject" ? "Changed the subject" : "Changed the preview text", merge: `meta-${key}`, typing: true}) }
  setTheme(patch, label) { this.edit([{op: "theme", patch}], {label, merge: `theme-${label}`}) }
  setColor(role, value, label) { this.setTheme(recolor(role, value, this.look), `Changed ${label.toLowerCase()}`) }
  resetTheme() { this.edit([{op: "theme", patch: Object.fromEntries(Object.keys(this.doc.theme || {}).map((k) => [k, null]))}], {label: "Went back to your brand"}) }

  // Makes this email's look the one every email has.
  async saveToBrand() {
    const {page: {kit}} = this, look = merge(kit.look, this.doc.theme)
    this.update({savingBrand: true})
    const reply = await fetch(this.urls.brand, {method: "PATCH", credentials: "same-origin", headers: {Accept: "application/json", "Content-Type": "application/json", "X-CSRF-Token": this.autosave.token}, body: JSON.stringify({look, lock_version: kit.lock_version})}).catch(() => null)
    const answer = await reply?.json().catch(() => null)
    this.update({savingBrand: false})
    if (reply?.status === 409 && answer?.kit) { this.useKit(answer.kit); return this.say("Someone changed your brand just now, so this email shows theirs. Try again to replace it.") }
    if (!reply?.ok || !answer?.kit) return this.say(answer?.errors?.[0] || "That didn’t save. Check your connection and try again.")
    this.useKit(answer.kit); this.resetTheme(); this.say("Your brand has this look now. Emails with a look of their own keep it.")
  }
  useKit(kit) {
    const {name, address, logo, fontsAt} = this.brand
    this.page.kit = kit; this.brand = kitFrom({...kit.look, name, address, fontsAt, ...(logo && {logo})}); this.canvas.draw(); this.measure()
  }

  /* ---------- Choosing a block ---------- */

  hover(id) { if (id !== this.state.hovered && !this.state.dragging) this.update({hovered: id}) }

  // `point` puts the caret there. `text` puts it at the end.
  select(id, {point = null, text = false} = {}) {
    if (this.state.line || this.state.also.length) this.update({line: null, also: []})
    if (id === this.state.selected && !point && !text) return
    this.history.seal()
    const {small, left, sheet} = this.state, kind = id && BLOCKS[find(this.doc, id).block.type].text, words = kind === "inline" || kind === "block"
    // On a phone a tap on a button brings its settings, not the keyboard.
    const open = small && id && point && !words; if (open) point = null
    const other = this.canvas.text && this.canvas.textFor !== id
    this.update({selected: id, left: id && (point || open) ? "block" : left, pop: null,
      sheet: !small ? sheet : open ? "box" : null})
    if (open) this.reveal(id)
    const then = () => { if (point || text) this.canvas.place(point) }
    if (other) this.canvas.draw().then(then); else { this.canvas.startText(); then(); this.moved() }
  }

  reveal(id) {
    setTimeout(() => {
      const stage = document.querySelector(".stage"), r = this.canvas.rectOf(id); if (!r) return
      // On a phone an open sheet hides the lower part of the email.
      const {top} = stage.getBoundingClientRect(), y = r.y + this.canvas.frame.getBoundingClientRect().top - top, sheet = this.state.sheet && document.querySelector({box: ".box-sheet", chat: ".chat", panel: ".left"}[this.state.sheet])
      const seen = sheet?.offsetHeight ? sheet.getBoundingClientRect().top - top : stage.clientHeight, edge = Math.min(60, seen / 6)
      if (y < edge || y + Math.min(r.h, seen / 2) > seen - edge) stage.scrollBy({top: y - seen / 3, behavior: calm() ? "auto" : "smooth"})
    }, 80)
  }
  goTo(issue) {
    this.update({review: false})
    if (!issue.id) { if (issue.title === "No subject") setTimeout(() => document.querySelector(".env input")?.focus()); return }
    this.select(issue.id); this.reveal(issue.id)
    this.openPanel("block")
  }

  /* ---------- Blocks ---------- */

  fresh(type) { return type === "columns" ? make("columns", {columns: [[], []]}) : make(type) }
  place(hit, offset = 0) { return {parent: hit.parent?.block.id, column: hit.parent?.column, index: hit.index + offset} }

  insert(blocks, to = null, label = null) {
    if (!to) {
      const {hit, doc} = this, top = hit && (hit.parent?.block.id || hit.block.id)
      const foot = doc.blocks.findIndex((b) => ["social", "footer"].includes(b.type))
      to = {index: top ? doc.blocks.findIndex((b) => b.id === top) + 1 : foot < 0 ? doc.blocks.length : foot}
    }
    // Nothing goes below the footer.
    if (!to.parent) to = {...to, index: blocks[0].type === "footer" ? this.doc.blocks.length : Math.min(to.index, this.body.length)}
    this.canvas.stopText(); const was = this.state.selected
    this.update({selected: blocks[0].id, also: [], line: null, sheet: null, pop: null})
    const ok = this.edit(blocks.map((block, n) => ({op: "insert", block, to: {...to, index: to.index + n}})), {label: label || `Added ${BLOCKS[blocks[0].type].label.toLowerCase()}`})
    if (ok) this.reveal(blocks[0].id); else this.update({selected: was})
    // New words are there to be replaced, so typing does that at once.
    if (ok && blocks.length === 1 && BLOCKS[blocks[0].type].text) this.canvas.draw().then(() => { if (this.canvas.textFor === blocks[0].id) this.canvas.place(null, {all: true}) })
    return ok
  }
  insertAfter(type) { this.insert([this.fresh(type)], this.place(this.hit, 1)) }

  nudge(by) {
    const {hit} = this; if (!hit) return
    const to = hit.index + by
    if (to < 0 || to >= hit.list.length) return this.say(by < 0 ? "Already first" : "Already last")
    if (!this.edit([{op: "move", id: hit.block.id, to: this.place(hit, by > 0 ? 2 : -1)}], {label: `Moved ${nameOf(hit.block)}`})) return
    this.say(`Moved to ${to + 1} of ${hit.list.length}`); this.reveal(hit.block.id)
  }
  duplicate() {
    const {hit} = this; if (!hit) return
    const block = copy(hit.block)
    this.canvas.stopText(); this.update({selected: block.id, also: []})
    if (this.edit([{op: "insert", block, to: this.place(hit, 1)}], {label: `Duplicated ${nameOf(block)}`})) this.reveal(block.id)
    else { this.update({selected: hit.block.id}); this.canvas.draw() }
  }
  remove() {
    const {hit} = this; if (!hit) return
    this.canvas.stopText(); this.update({selected: null, also: []})
    this.edit([{op: "remove", id: hit.block.id}], {label: `Deleted ${nameOf(hit.block)}`})
    this.say(`Deleted ${nameOf(hit.block)}`, "Undo", () => this.step("undo"))
  }
  setColumns(block, n) {
    const next = structuredClone(block); while (next.columns.length < n) next.columns.push([])
    const spare = next.columns.splice(n).flat(); if (spare.length) next.columns[n - 1].push(...spare)
    for (const i of [3, 4]) if (i > n) delete next.style[`bg${i}`]
    this.edit([{op: "set", id: block.id, block: next}], {label: `Changed to ${n} columns`})
  }

  /* ---------- Pictures ---------- */

  // The address of the uploaded picture. Throws an Error to show to the person.
  async upload(file) {
    this.update({uploading: this.state.uploading + 1})
    try {
      const ready = await prepare(file, this.page.maxImageBytes), body = new FormData(); body.append("file", ready)
      const reply = await fetch(this.urls.upload, {method: "POST", body, credentials: "same-origin", headers: {Accept: "application/json", "X-CSRF-Token": this.autosave.token}}).catch(() => null)
      const answer = await reply?.json().catch(() => null)
      if (!reply?.ok || !answer?.url) throw new Error(answer?.error || "That didn’t upload. Check your connection and try again.")
      this.update({images: [{url: answer.url, name: answer.name}, ...this.state.images]})
      return answer.url
    } finally { this.update({uploading: this.state.uploading - 1}) }
  }

  // Pictures dragged from the computer onto the email.
  fileDrag(e) {
    if (![...(e.dataTransfer?.types || [])].includes("Files")) return
    e.preventDefault()
    if (e.type === "dragleave") return this.update({dragging: null})
    const target = this.canvas.dropAt(e.clientX, e.clientY, true)
    if (e.type === "dragover") { e.dataTransfer.dropEffect = "copy"; return this.update({dragging: {target}}) }
    this.update({dragging: null})
    const over = find(this.doc, this.canvas.blockAt(e.target))?.block, files = [...e.dataTransfer.files]
    this.addPictures(files, target.to, files.length === 1 && over?.type === "image" && !over.props.src ? over.id : null)
  }
  async addPictures(files, to, fill = null) {
    try {
      for (const file of files) {
        this.say("Uploading the picture")
        const src = await this.upload(file)
        if (fill && find(this.doc, fill)) this.edit([{op: "update", id: fill, props: {src}}], {label: "Changed the picture"})
        else { this.insert([make("image", {src})], to); to = {...to, index: to.index + 1} }
        this.say("Added. Say what’s in it under Alt text.")
      }
    } catch (e) { this.say(e.message) }
  }

  /* ---------- Panels, popovers, looking around ---------- */

  openPanel(left) { this.update({left, ...(this.state.small ? {sheet: "panel"} : {})}) }
  openAdd() { this.openPanel("add") }
  openPop(kind, anchor, more = {}) { this.update({pop: {kind, rect: anchor.getBoundingClientRect(), back: anchor, ...more}}) }
  closePop({focus = false} = {}) {
    const {pop} = this.state; if (!pop) return
    this.update({pop: null}); if (focus && pop.back?.isConnected) pop.back.focus()
  }
  view(patch) { this.update({...patch, pop: null}); if (patch.person) this.canvas.stopText(); this.canvas.draw() }

  async variables() { return this.variableList ||= fetch(this.urls.variables, {credentials: "same-origin", headers: {Accept: "application/json"}}).then((r) => r.ok ? r.json() : Promise.reject(r)).catch(() => { this.variableList = null; return [] }) }

  /* ---------- Saving and leaving ---------- */

  // Each save says whether the email is still scheduled, and if that save took
  // it off, when it was going out: it may have been scheduled in another tab.
  planned({status, scheduledFor, offSchedule}) {
    if (!status || (!offSchedule && status === this.page.status && scheduledFor === this.page.scheduledFor)) return
    const was = this.page.scheduledFor; Object.assign(this.page, {status, scheduledFor})
    this.update({offSchedule: status === "draft" ? offSchedule || was || this.state.offSchedule : null})
  }

  // The other version replaces this one as a normal change, so undo brings
  // this one back.
  takeTheirs() {
    const {email} = this.state.conflict
    this.canvas.stopText(); this.history.seal(); this.history.commit([{op: "replace", doc: opened(email)}], {label: "Loaded the newer version"})
    this.autosave.resolve(email.revision); this.changed()
  }
  keepMine() { this.autosave.resolve(this.state.conflict.email.revision) }

  async leave(url) { await this.autosave.flush(); location.href = url }

  async sendTest() {
    if (!await this.autosave.flush()) throw new Error("The latest changes aren’t saved yet, so no test was sent.")
    const reply = await fetch(this.urls.test, {method: "POST", credentials: "same-origin", headers: {Accept: "application/json", "X-CSRF-Token": this.autosave.token}}).catch(() => null)
    const answer = await reply?.json().catch(() => null)
    if (!reply?.ok) throw new Error(answer?.message || "The test didn’t go out. Try again in a minute.")
    return answer.message
  }

  /* ---------- Keys ---------- */

  key(e) {
    // The text editor marks Escape and Ctrl Z as handled, but leaves them to us.
    if ((e.defaultPrevented && e.target.ownerDocument === document) || document.querySelector("dialog[open]")) return
    const mod = e.metaKey || e.ctrlKey, k = e.key.toLowerCase(), {selected, pop} = this.state
    const field = e.target.closest?.("input,textarea,select"), writing = field || e.target.closest?.("[contenteditable]")
    const stop = (act) => { e.preventDefault(); act() }
    // A field with something not applied yet keeps its own undo.
    if (mod && (k === "z" || k === "y") && !field?.dataset.draft) return stop(() => this.step(k === "y" || e.shiftKey ? "redo" : "undo"))
    if (mod && k === "j") return stop(() => { const box = document.getElementById("ask-here"); if (box) box.focus(); else this.openChat({focus: true}) })
    if (mod && k === "s") return stop(() => this.autosave.flush())
    if (e.key === "Escape") {
      if (pop) return stop(() => this.closePop({focus: true}))
      if (writing && !field) return stop(() => this.canvas.leaveText())
      return selected && !field && this.select(null)
    }
    if (!selected || field) return
    if (e.altKey && (k === "arrowup" || k === "arrowdown")) return stop(() => this.nudge(k === "arrowup" ? -1 : 1))
    if (mod && k === "d") return stop(() => this.duplicate())
    // Only from the email or the outline, so Backspace on a setting is harmless.
    const near = e.target.ownerDocument !== document || e.target === document.body || e.target.closest(".outline, .blockbar")
    if (!writing && near && (k === "delete" || k === "backspace")) return stop(() => this.remove())
    if (!writing && e.target.ownerDocument !== document && k === "enter" && this.canvas.text) stop(() => this.canvas.place())
  }
}
