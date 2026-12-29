// The email itself, in an iframe: draws it, finds blocks under the pointer, and
// puts the text editor on the one being written. It holds no document of its
// own. Everything it needs comes from the Editor, and every change goes back
// through it.
import {BLOCKS} from "../email_blocks/registry.js"
import {ANY_SITE, find, fixedSite, hasTag} from "../email_blocks/document.js"
import {heldFor} from "../email_blocks/checks.js"
import {toHtml, brandFor, WAITING} from "../email_blocks/compile.js"
import {roleHex} from "../email_blocks/brand.js"
import {mountText, toEditor} from "./richtext.js"

const picture = (label) => `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="1200" height="640"><rect width="100%" height="100%" fill="#e4e4e7"/><text x="600" y="330" text-anchor="middle" font-family="Helvetica,Arial" font-size="38" fill="#52525b">${label}</text></svg>`)}`
const EMPTY = picture("Choose a picture")
export const asset = (src) => src || EMPTY
// A picture nobody said yes to yet. Its address goes along in the fragment,
// which is never sent anywhere, until `waitingBox` shows it as text.
const HOLD = `${WAITING}#`

// Styles only the editor adds to the email while you work on it.
const EDIT_CSS = `html{overflow:hidden}body{margin:0;-webkit-font-smoothing:antialiased;cursor:default}
.lw-tag{background:rgba(234,88,12,.13);border-radius:3px;box-shadow:0 0 0 2px rgba(234,88,12,.13);cursor:default}
.lw-tag.gap{background:rgba(225,29,72,.16);box-shadow:0 0 0 2px rgba(225,29,72,.16)}
.tx{cursor:text}.ProseMirror{outline:none;white-space:pre-wrap;word-break:break-word;caret-color:#ea580c}.ProseMirror p{margin:0 0 1em}.ProseMirror p:last-child{margin-bottom:0}
.ProseMirror a,.tx a{color:inherit}.ProseMirror a{text-decoration:underline;color:var(--link)}.ProseMirror ul,.ProseMirror ol{margin:0 0 1em;padding-left:1.3em}.ProseMirror li p{margin:0}
[contenteditable]:focus{outline:none}.empty-col{outline:1.5px dashed #a1a1aa;outline-offset:-6px}
.lw-wait{box-sizing:border-box;padding:16px;background:#e4e4e7;color:#27272a;text-align:left;font:13px/1.45 Helvetica,Arial,sans-serif;white-space:normal}.lw-wait b{display:block;margin-bottom:4px}
.lw-wait p{margin:8px 0 0}.lw-wait span{display:block;font:12px/1.45 ui-monospace,Menlo,monospace;overflow-wrap:anywhere;direction:ltr;unicode-bidi:bidi-override}.lw-wait button{margin:10px 8px 0 0;padding:6px 12px;border:1px solid #a1a1aa;border-radius:6px;background:#fff;color:#18181b;font:600 13px/1.3 Helvetica,Arial,sans-serif;cursor:pointer}.lw-wait button:focus-visible{outline:2px solid #ea580c;outline-offset:2px}
body.noimg img{visibility:hidden}body.noimg td:has(>img),body.noimg td:has(>a>img){background:repeating-linear-gradient(45deg,#8883 0 6px,#8881 6px 12px);position:relative}
body.noimg td[data-alt]::after{content:attr(data-alt);position:absolute;inset:0;display:flex;align-items:center;justify-content:center;text-align:center;font:14px/1.4 Helvetica,Arial;padding:8px;color:#555}
.ghosted{opacity:.35}`
// Nothing in an email may run in the app's own page.
const POLICY = "default-src 'none'; img-src https: http: data:; style-src 'unsafe-inline'"

export class Canvas {
  constructor(editor, mjml) { this.editor = editor; this.mjml = mjml; this.text = null; this.textFor = null; this.turn = 0 }

  attach(frame) {
    if (!frame || frame === this.frame) return
    this.frame = frame
    const fd = frame.contentDocument, ed = this.editor
    fd.open(); fd.write(`<!doctype html><html lang="en"><head><meta http-equiv="Content-Security-Policy" content="${POLICY}"><style id="ed"></style><style id="mail"></style></head><body></body></html>`); fd.close()
    fd.getElementById("ed").textContent = EDIT_CSS
    fd.addEventListener("click", (e) => { if (e.target.closest("a")) e.preventDefault() })
    fd.addEventListener("mousedown", (e) => {
      const id = this.blockAt(e.target)
      ed.closePop()
      if (e.target.closest(".empty-col")) ed.openAdd()
      if (id !== ed.state.selected) { e.preventDefault(); ed.select(id, {point: {x: e.clientX, y: e.clientY}}) }
    })
    fd.addEventListener("mousemove", (e) => ed.hover(this.blockAt(e.target)))
    fd.addEventListener("mouseleave", () => ed.hover(null))
    fd.addEventListener("keydown", (e) => ed.key(e))
    for (const kind of ["dragover", "drop", "dragleave"]) fd.addEventListener(kind, (e) => ed.fileDrag(e))
    new ResizeObserver(() => { this.fit(); ed.moved() }).observe(fd.body)
    return this.draw()
  }

  get doc() { return this.frame?.contentDocument }
  get host() { return this.doc?.querySelector("#host") }
  node(id) { return this.doc.querySelector(`.b-${id}`) }
  blockAt(node) { return node.closest?.(".lwb")?.className.match(/b-(\w+)/)[1] || null }
  rectOf(id) {
    const node = this.host && (this.doc.querySelector(`.top-${id}`) || this.node(id))
    if (!node) return null
    const r = node.getBoundingClientRect()
    return {x: r.left, y: r.top, w: r.width, h: r.height}
  }
  fit() { if (this.host) this.frame.style.height = `${this.host.offsetHeight}px` }

  async draw() {
    if (!this.frame) return
    this.syncText()
    const turn = ++this.turn, {editor} = this, {dark, person, noImages} = editor.state
    const wrapTag = (value, name) => value ? `<span class="lw-tag">${value}</span>` : `<span class="lw-tag gap">${name.replace(/_/g, " ")} missing</span>`
    const {html} = await toHtml(this.mjml, editor.doc, editor.brand, {preview: true, dark, asset: (src) => !src || editor.shows(src) ? asset(src) : HOLD + encodeURIComponent(src), person: person.values, wrapTag})
    if (turn !== this.turn || !this.frame.isConnected) return
    const open = this.textFor === editor.state.selected && this.text?.state, caret = open && {from: open.selection.from, to: open.selection.to, focus: this.text.isFocused}
    this.stopText()
    const next = new DOMParser().parseFromString(html, "text/html"), fd = this.doc
    fd.getElementById("mail").textContent = [...next.querySelectorAll("style")].map((s) => s.textContent).join("\n")
    fd.body.className = next.body.className + (noImages ? " noimg" : ""); fd.body.style.cssText = next.body.style.cssText
    fd.body.style.setProperty("--link", roleHex(brandFor(editor.brand, editor.doc), "primary", {dark}))
    // Sections that did not change are kept, so images and scroll stay still.
    const wrap = next.body.querySelector(".body-bg, [role=article]") || next.body
    let host = this.host
    if (!host) { host = fd.createElement("div"); host.id = "host"; host.style.padding = "24px 0"; fd.body.append(host) }
    const old = new Map([...host.children].map((n) => [n.lwSource, n]))
    host.replaceChildren(...[...wrap.children].map((n) => {
      const source = n.outerHTML, keep = old.get(source)
      if (keep) { old.delete(source); return keep }
      const fresh = fd.importNode(n, true); fresh.lwSource = source
      fresh.querySelectorAll("a").forEach((a) => { a.tabIndex = -1 })
      fresh.querySelectorAll("img").forEach((i) => { if (i.src.startsWith(HOLD)) this.waitingBox(i) })
      fresh.querySelectorAll("img").forEach((i) => { i.closest("td").dataset.alt = i.alt || "No alt text"; i.addEventListener("load", () => { this.fit(); editor.moved() }) })
      return fresh
    }))
    this.fit(); this.startText(caret); editor.moved()
  }

  // The gray box in place of a picture that is waiting: its whole address, as
  // text, and the two things a person can do.
  waitingBox(img) {
    const src = decodeURIComponent(img.src.slice(HOLD.length)), fd = this.doc, {editor} = this, id = this.blockAt(img)
    const box = fd.createElement("div"), part = (tag, textContent) => { const el = Object.assign(fd.createElement(tag), {textContent}); box.append(el); return el }
    box.className = "lw-wait"
    const held = Object.hasOwn(editor.held, src)
    part("b", held ? "This picture can’t be used yet" : "This picture is waiting for you"); part("span", src)
    if (held) part("p", `${heldFor(editor.held[src])} Take that out, or use another picture.`)
    else if (hasTag(src) && !fixedSite(src)) part("p", ANY_SITE)
    for (const [label, act] of [...(held ? [] : [["Use it", () => editor.accept(src)]]), ["Remove", () => editor.removePicture(id)]])
      Object.assign(part("button", label), {type: "button", onclick: (e) => { e.preventDefault(); act() }})
    ;(img.closest("a") || img).replaceWith(box)
  }

  startText(caret = null) {
    const {editor} = this, block = find(editor.doc, editor.state.selected)?.block, kind = block && BLOCKS[block.type].text, root = block && this.host && this.node(block.id)
    if (!kind || !root || this.text) return
    this.textFor = block.id
    // The text editor is about to change this section, so never reuse it.
    const section = root.closest("#host > *"); if (section) section.lwSource = null
    const label = `${BLOCKS[block.type].label} text`, onChange = (text) => { this.textNow = text; editor.type(block.id, text) }
    this.textNow = block.props.text
    if (kind === "plain") {
      const fd = this.doc, a = root.querySelector("a, p"); a.textContent = a.textContent.trim(); a.contentEditable = "plaintext-only"
      a.setAttribute("role", "textbox"); a.setAttribute("aria-label", label)
      a.oninput = () => onChange(a.textContent.trim())
      a.onkeydown = (e) => { if (e.key === "Enter") { e.preventDefault(); this.leaveText() } }
      this.text = {isFocused: false, destroy() {}, set: (value) => { a.textContent = value }, focus: () => { a.focus(); fd.getSelection().selectAllChildren(a); fd.getSelection().collapseToEnd() }, blur: () => a.blur()}
      return
    }
    const inline = kind === "inline"
    this.text = mountText({
      element: inline ? root.querySelector("h1,h2,h3") : root.querySelector(":scope > div"), html: block.props.text, inline, label, values: editor.state.person.values,
      onChange, onSelection: () => editor.moved(), onEnter: () => editor.insertAfter("text")
    })
    this.text.inline = inline
    if (!caret) return
    this.focusText(caret, caret.focus)
  }
  // Tiptap's own focus command waits a frame, and a key pressed in that gap
  // goes to the wrong place.
  focusText(at, focus = true) {
    this.text.commands.setTextSelection(at)
    if (focus) this.text.view.focus()
  }
  // Drawing takes a moment. Until then the open text has to match the document,
  // or typing right after an undo would bring back what was undone.
  syncText() {
    const {text, editor} = this, html = text && find(editor.doc, this.textFor)?.block.props.text
    if (html === undefined || html === null || html === this.textNow) return
    this.textNow = html
    if (text.commands) text.commands.setContent(text.inline ? `<p>${toEditor(html)}</p>` : toEditor(html), {emitUpdate: false}); else text.set(html)
  }
  stopText() { this.text?.destroy(); this.text = null; this.textFor = null }
  leaveText() { if (this.text?.commands) this.text.view.dom.blur(); else this.text?.blur(); this.frame.contentWindow.focus() }

  // Puts the caret where the pointer was, or at the end.
  place(point) {
    const {text} = this
    if (!text) return this.frame.contentWindow.focus()
    if (!text.commands) return text.focus()
    const at = point && text.view.posAtCoords({left: point.x, top: point.y})
    this.focusText(at ? at.pos : text.state.doc.content.size)
  }

  // Where something dropped at x, y (in the email's own pixels) would go.
  dropAt(x, y, nested) {
    const {doc} = this.editor, rects = (list) => list.map((b) => this.rectOf(b.id)).filter(Boolean)
    const slot = (all) => { const i = all.findIndex((r) => y < r.y + r.h / 2); return i < 0 ? all.length : i }
    if (nested) for (const b of doc.blocks) for (let i = 0; i < (b.columns?.length || 0); i++) {
      const r = this.doc.querySelector(`.cell-${b.id}-${i}`)?.getBoundingClientRect()
      if (!r || x < r.left || x > r.right || y < r.top || y > r.bottom) continue
      const all = rects(b.columns[i]), index = slot(all)
      const line = !all.length ? r.top + r.height / 2 : index < all.length ? all[index].y : all.at(-1).y + all.at(-1).h
      return {x: r.left, y: line, w: r.width, to: {parent: b.id, column: i, index}}
    }
    const all = rects(this.editor.body)
    if (!all.length) return {x: 0, y: 20, w: 300, to: {index: 0}}
    const index = slot(all), r = all[Math.min(index, all.length - 1)]
    return {x: r.x, y: index < all.length ? r.y : r.y + r.h, w: r.w, to: {index}}
  }
}
