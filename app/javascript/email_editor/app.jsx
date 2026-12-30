import {Fragment, useCallback, useEffect, useRef, useState} from "react"
import {BLOCKS} from "../email_blocks/registry.js"
import {bytes, CLIP} from "../email_blocks/compile.js"
import {find} from "../email_blocks/document.js"
import {detail, reads, tag} from "../email_blocks/markup.js"
import {Dialog, EditorProvider, Glyph, Popover, Seg, useEditor} from "./parts.jsx"
import {Issues, LeftPanel} from "./panels.jsx"
import {Chat} from "./agent_panel.jsx"
import {AskLine, BoxInside} from "./ask_box.jsx"
import {BlockBar, Overlay} from "./overlay.jsx"
import {MailApp} from "./fonts.jsx"

export const App = ({editor}) => <EditorProvider value={editor}><Shell /></EditorProvider>

function Shell() {
  const editor = useEditor(), {phone, small, chat, sheet, dragging, toast, pop, review, conflict} = editor.state
  return <div className={`editor${phone ? " phone" : ""}${chat && !small ? " chatting" : ""}`} data-sheet={small ? sheet || "" : ""}>
    <Top /><LeftPanel /><Stage />{(small ? sheet === "chat" : chat) && <Chat />}{small && sheet === "box" && <aside className="box-sheet" aria-label="Change this block"><BoxInside /></aside>}{small && <Dock />}
    {dragging?.label && <div className="drag-label" style={{transform: `translate(${dragging.x + 12}px,${dragging.y + 8}px)`}}>{dragging.label}</div>}
    <div className={toast ? "toast on" : "toast"} role="status">{toast?.text}{toast?.action && <button type="button" onClick={() => { editor.update({toast: null}); toast.run() }}>{toast.action}</button>}</div>
    {pop && <Pop key={pop.kind + pop.index} />}
    {conflict ? <Conflict /> : review && <Review />}
  </div>
}

/* ---------- Top ---------- */

function Top() {
  const editor = useEditor(), {state, history, page, stops} = editor, {small, phone, dark} = state
  const when = page.scheduledFor && moment(page.scheduledFor)
  return <header className="top">
    <div className="top-l">
      <a className="link" href={editor.urls.campaigns} onClick={(e) => { if (e.metaKey || e.ctrlKey || e.shiftKey) return; e.preventDefault(); editor.leave(editor.urls.campaigns) }}>{small ? "Back" : "Campaigns"}</a>
      <h1 className={small ? "unseen" : "subject"}>{reads(editor.doc.meta.subject, editor.state.person.values) || "No subject yet"}</h1>
      {!small && <span className="pill" title={when ? "Changing it takes it off the schedule" : undefined}>{when ? `Goes out ${when}` : page.status}</span>}
      <SaveState />
    </div>
    {!small && <div className="top-c"><Seg label="Screen" options={[[false, "Computer"], [true, "Phone"]]} value={phone} onPick={(v) => editor.view({phone: v})} /><Seg label="Mode" options={[[false, "Light"], [true, "Dark"]]} value={dark} onPick={(v) => editor.view({dark: v})} /><MailApp fonts={editor.look.fonts} similar={state.similarFonts} onPick={(v) => editor.view({similarFonts: v})} /></div>}
    <div className="top-r">
      <button type="button" className="btn ghost" disabled={!history.canUndo} title="Undo (Ctrl or Cmd Z)" onClick={() => editor.step("undo")}>Undo</button>
      <button type="button" className="btn ghost" disabled={!history.canRedo} title="Redo (Ctrl or Cmd Shift Z)" onClick={() => editor.step("redo")}>Redo</button>
      {small && <button type="button" className="btn ghost" onClick={() => editor.view({dark: !dark})}>{dark ? "Light" : "Dark"}</button>}
      {!small && <button type="button" className="btn ghost" aria-pressed={state.left === "versions"} onClick={() => editor.openPanel("versions")}>Versions</button>}
      {!small && page.agent.ready && <button type="button" className="btn" aria-pressed={state.chat} onClick={() => state.chat ? editor.closeChat() : editor.openChat({focus: true})}>Agent</button>}
      <button type="button" className="btn primary" onClick={() => editor.openReview()}>Review{stops.length > 0 && <span className="count" aria-label={`, ${stops.length} to fix`}>{stops.length}</span>}</button>
    </div>
  </header>
}
const SaveState = () => {
  const {save} = useEditor().state
  return <span className="save mono" data-save={save.status}>{{saved: "Saved", saving: "Saving"}[save.status] || "Not saved"}</span>
}

// Why the email isn't saved, in words, for as long as it isn't.
function SaveProblem() {
  const editor = useEditor(), {save} = editor.state
  if (save.status === "offline") return <Banner>Not saved. The server can’t be reached. Keep this tab open and it will save by itself.</Banner>
  if (save.status === "signed-out") return <Banner>Not saved. You’ve been signed out. <a href={editor.urls.campaigns} target="_blank" rel="noreferrer">Sign in in another tab</a> and this will save.</Banner>
  if (save.status === "locked") return <Banner>Not saved. This campaign is already going out, so its email can’t change. <a href={editor.urls.campaign}>See the campaign</a></Banner>
  if (save.status !== "refused") return null
  // "text ab12: the message" points at a block.
  const [, id, message] = save.errors[0].match(/^\w+ (\w+)(?: [\w.]+)?: ([\s\S]*)/) || [], block = id && find(editor.doc, id)?.block
  return <Banner>Not saved. {block ? <>{BLOCKS[block.type].label}: {message}. <button type="button" onClick={() => { editor.select(id); editor.reveal(id) }}>Show me</button></> : save.errors[0]}</Banner>
}
// Changing a scheduled email makes it a draft again, so whoever schedules it has
// seen what goes out.
function OffSchedule() {
  const editor = useEditor(), {offSchedule} = editor.state
  if (!offSchedule) return null
  return <p className="banner note" role="status">This email was going out {moment(offSchedule)}. You changed it, so it’s a draft again and won’t go out by itself. <button type="button" onClick={() => editor.leave(editor.urls.audience)}>Schedule it again</button> when you’re done.</p>
}
const moment = (time) => new Date(time).toLocaleString([], {weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit"})
const Banner = ({children}) => <p className="banner" role="alert">{children}</p>

/* ---------- Stage ---------- */

function Stage() {
  const editor = useEditor(), {canvas} = editor, frame = useCallback((el) => { canvas.attach(el) }, [canvas])
  return <main className="stage" aria-label="Email" onScroll={() => editor.moved()} onMouseDown={(e) => { if (!e.target.closest(".paper, .banner")) editor.select(null) }}>
    <SaveProblem /><OffSchedule />
    <div className="paper"><MetaRow /><Envelope /><div className="canvas"><iframe ref={frame} className="email" title="The email you are writing" /><Overlay /></div></div>
  </main>
}

function MetaRow() {
  const editor = useEditor(), {person, noImages, html} = editor.state, size = bytes(html), full = Math.min(1, size / CLIP)
  return <div className="meta-row">
    <button type="button" className="link mono" aria-haspopup="dialog" onClick={(e) => editor.openPop("people", e.currentTarget)}>Viewing as {person.label}</button>
    <button type="button" className="link mono" aria-pressed={noImages} onClick={() => editor.view({noImages: !noImages})}>{noImages ? "Pictures are off" : "Turn pictures off"}</button>
    <span className="weight mono" title="Gmail cuts emails off at about 102 KB"><i style={{"--f": full}} className={full > 0.8 ? "hot" : undefined} />{Math.round(size / 1024)} of 102 KB</span></div>
}

function Envelope() {
  const editor = useEditor(), {meta} = editor.doc, {from, setup} = editor.page, subject = useRef(null)
  const field = (key, label, hint, ref) => <input ref={ref} aria-label={label} value={meta[key] || ""} placeholder={hint} spellCheck onFocus={() => editor.aboutLine(key)} onChange={(e) => editor.setMeta(key, e.target.value)} />
  const personalize = (e) => {
    const el = subject.current, at = el.selectionStart ?? el.value.length
    editor.openPop("tags", e.currentTarget, {onInsert: ({name, fallback}) => {
      const t = tag(name, fallback), to = at + t.length
      editor.setMeta("subject", el.value.slice(0, at) + t + el.value.slice(at)); el.focus(); setTimeout(() => el.setSelectionRange(to, to))
    }})
  }
  const {line, small} = editor.state, first = setup.steps.find((s) => s.url && s.key !== "sender"), sender = first ? {url: first.url, text: "Set up sending"} : {url: editor.urls.audience, text: "Choose a sender"}
  return <div className="env">
    <div><span>From</span><span>{from || <a href={sender.url} onClick={(e) => { e.preventDefault(); editor.leave(sender.url) }}>{sender.text}</a>}</span></div>
    <div><span aria-hidden="true">Subject</span>{field("subject", "Subject", "What is this email about?", subject)}<button type="button" className="link quiet" aria-haspopup="dialog" aria-label="Personalize the subject" onClick={personalize}>Personalize</button></div>
    <div><span aria-hidden="true">Preview text</span>{field("preheader", "Preview text", "The line after the subject in the inbox")}</div>
    {line && !small && editor.page.agent.ready && !editor.agent.out && <div className="ask-box line"><AskLine key={line} label={`Ask the agent about the ${line === "subject" ? "subject" : "preview text"}`} /></div>}
  </div>
}

/* ---------- Phones ---------- */

function Dock() {
  const editor = useEditor(), {selected, sheet, issues, left} = editor.state
  const open = sheet === "chat" ? "agent" : sheet === "panel" ? left : null
  const pick = (k) => () => open === k ? editor.update({sheet: null}) : k === "agent" ? editor.openChat() : editor.openPanel(k)
  return <nav className="dock" aria-label="Tools">{selected && <BlockBar />}<div className="dock-row">
    {[...(editor.page.agent.ready ? [["agent", "Agent"]] : []), ["add", "Add"], ["outline", "Outline"], ["look", "Look"]].map(([k, label]) => <button key={k} type="button" aria-pressed={open === k} onClick={pick(k)}>{label}</button>)}
    <button type="button" aria-pressed={open === "checks"} onClick={pick("checks")}>{issues.length ? `Checks ${issues.length}` : "Checks"}</button></div></nav>
}

/* ---------- Popovers ---------- */

const Pop = () => { const Kind = {add: AddHere, link: LinkTo, tags: Tags, people: People}[useEditor().state.pop.kind]; return <Kind /> }

function AddHere() {
  const editor = useEditor(), {index} = editor.state.pop
  return <Popover label="Add a block here"><div className="quick">{Object.entries(BLOCKS).map(([type, {label}]) =>
    <button key={type} type="button" onClick={() => editor.insert([editor.fresh(type)], {index})}><Glyph type={type} /><span>{label}</span></button>)}</div></Popover>
}

function LinkTo() {
  const editor = useEditor(), {text} = editor.canvas, on = !!text?.isActive("link"), [url, setUrl] = useState(text?.getAttributes("link").href || "")
  const [bad, setBad] = useState(false), nothing = text?.state.selection.empty && !on
  const apply = (value) => {
    let v = value.trim(); if (v && !/^[a-z]+:|^\{[{%]/i.test(v)) v = /^[^\s@/]+@[^\s@/]+$/.test(v) ? `mailto:${v}` : `https://${v}`
    if (v && !/^(https?:\/\/\S|mailto:\S|tel:\S|sms:\S|\{[{%])/i.test(v)) return setBad(true)
    editor.closePop(); const c = editor.canvas.text.chain().focus().extendMarkRange("link"); (v ? c.setLink({href: v}) : c.unsetLink()).run()
  }
  return <Popover label="Link"><h2>Link</h2>{nothing ? <p className="note">Select some words first.</p> : <form className="row" onSubmit={(e) => { e.preventDefault(); apply(url) }}>
    <input type="text" inputMode="url" aria-label="Link address" placeholder="https://" value={url} aria-invalid={bad} onChange={(e) => { setUrl(e.target.value); setBad(false) }} />
    <button className="btn tiny primary">Apply</button>{on && <button type="button" className="btn tiny" onClick={() => apply("")}>Remove</button>}</form>}
    {bad && <p className="problem" role="alert">Use a web address, an email address or tel: and a number.</p>}</Popover>
}

const HIDDEN = ["unsubscribe_url", "sender_postal_address"]
function Tags() {
  const editor = useEditor(), {pop, person} = editor.state, [list, setList] = useState(null), [q, setQ] = useState("")
  useEffect(() => { Promise.all([editor.variables(), editor.details()]).then(([all]) => setList(all.filter((v) => /^[\w.]+$/.test(v.name) && !HIDDEN.includes(v.name)))) }, [editor])
  const shown = (list || []).filter((v) => v.name.toLowerCase().includes(q.toLowerCase().replace(/ /g, "_")))
  return <Popover label="Insert a personal detail"><h2>Insert a personal detail</h2><p className="note">The fallback shows for people who have none on file.</p>
    {list?.length > 8 && <input type="text" className="find" aria-label="Find a detail" placeholder="Find" value={q} onChange={(e) => setQ(e.target.value)} />}
    <div className="tag-list">{list === null ? <p className="note">Loading</p> : shown.length === 0 ? <p className="note">None found.</p> : shown.map((v) => <TagRow key={v.name} name={v.name} value={detail(person.values, v.name)} onInsert={(fallback) => { editor.closePop(); pop.onInsert({name: v.name, fallback}) }} />)}</div></Popover>
}
function TagRow({name, value, onInsert}) {
  const [fallback, setFallback] = useState(""), label = name.replace(/_/g, " ")
  return <form className="tag-row" onSubmit={(e) => { e.preventDefault(); onInsert(fallback.replace(/[{}"<>]/g, "").trim()) }}><span><b>{label}</b><small>{value || "Not on file"}</small></span>
    <input type="text" aria-label={`Fallback for ${label}`} placeholder="Fallback" value={fallback} onChange={(e) => setFallback(e.target.value)} /><button className="btn tiny" aria-label={`Insert ${label}`}>Insert</button></form>
}

function People() {
  const editor = useEditor()
  return <Popover label="View as"><h2>View as</h2>{editor.page.people.map((p) => <button key={p.label} type="button" className="menu" aria-current={p === editor.state.person || undefined} onClick={() => editor.view({person: p})}>{p.label}</button>)}</Popover>
}

/* ---------- Dialogs ---------- */

function Review() {
  const editor = useEditor(), {stops, page: {setup}} = editor, left = setup.steps.length > 0, [test, setTest] = useState({}), close = () => editor.update({review: false})
  const send = async () => { setTest({busy: true}); try { setTest({text: await editor.sendTest()}) } catch (e) { setTest({text: e.message, bad: true}) } }
  return <Dialog label="Review" onClose={close}>
    <h2>{stops.length ? `${stops.length} thing${stops.length > 1 ? "s" : ""} to fix first` : left ? "The email is ready" : "Ready for a test"}</h2>
    {stops.length > 0 && !left && <p>{`This email can’t go out until ${stops.length > 1 ? "these are" : "this is"} done.${setup.test ? " You can still send yourself a test." : ""}`}</p>}
    {!left && !stops.length && <p>Send yourself a copy and read it on your phone. Then choose who gets it.</p>}
    {stops.length > 0 && <Issues issues={stops} />}
    {left && <SetUp steps={setup.steps} also={stops.length > 0} />}
    {test.text && <p className={test.bad ? "problem" : "good"} role="status">{test.text}</p>}
    <div className="row end"><button type="button" className="btn ghost" onClick={close}>Keep editing</button>
      {setup.test && <button type="button" className="btn" disabled={test.busy} onClick={send}>{test.busy ? "Sending" : "Send me a test"}</button>}
      <button type="button" className="btn primary" onClick={() => { close(); editor.leave(editor.urls.audience) }}>Choose who gets it</button></div>
  </Dialog>
}

// What the team still has to do, as one sentence with a link for each.
function SetUp({steps, also}) {
  const joint = (i) => i === 0 ? "" : i === steps.length - 1 ? " and " : ", "
  return <p className="set-up">Before you can send, {also && "also "}{steps.map(({key, text, url}, i) => <Fragment key={key}>{joint(i)}{url ? <a href={url} target="_blank" rel="noreferrer">{text}</a> : text}</Fragment>)}.</p>
}

function Conflict() {
  const editor = useEditor(), {by} = editor.state.conflict
  return <Dialog label="This email was changed somewhere else">
    <h2>{by === "you" ? "You changed this email in another tab" : `${by || "Someone else"} changed this email`}</h2>
    <p>Your latest changes here aren’t saved yet. Load the newer version, and Undo brings yours back. Or keep yours, which replaces the newer one.</p>
    <div className="row end"><button type="button" className="btn" onClick={() => editor.keepMine()}>Keep mine</button><button type="button" className="btn primary" onClick={() => editor.takeTheirs()}>Load the newer version</button></div>
  </Dialog>
}
