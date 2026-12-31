// The panel beside the email: the chosen block, what can go in, the order of
// things, the look of this email, the checks, and earlier versions.
import {Fragment, useMemo, useEffect, useState, useId} from "react"
import {BLOCKS, fieldsOf} from "../email_blocks/registry.js"
import {FontNote, FontOptions} from "./fonts.jsx"
import {COLOR_ROLES, HEADING_WEIGHTS, roleHex} from "../email_blocks/brand.js"
import {find} from "../email_blocks/document.js"
import {reads} from "../email_blocks/markup.js"
import {LAYOUTS} from "./layouts.js"
import {startDrag} from "./drag.js"
import {Glyph, Issue, Seg, Tabs, Thumb, useEditor} from "./parts.jsx"
import {Control, NumberField, ToggleField} from "./fields.jsx"

export function LeftPanel() {
  const editor = useEditor(), {left, issues} = editor.state, Panel = {block: Design, add: Add, outline: Outline, look: Look, checks: Checks, versions: Versions}[left]
  const tabs = [["block", "Block"], ["add", "Add"], ["outline", "Outline"], ["look", "Look"], ["checks", issues.length ? `Checks ${issues.length}` : "Checks"]]
  return <aside className="left" aria-label="Email settings"><Tabs label="Email settings" name="left" value={left} onChange={(k) => editor.update({left: k})} tabs={left === "versions" ? [["versions", "Versions"], ["add", "Back"]] : tabs}><Panel /></Tabs></aside>
}

/* ---------- Left ---------- */

function Add() {
  const editor = useEditor(), {brand, mjml, look} = editor, theme = editor.doc.theme, key = JSON.stringify(theme)
  const previews = useMemo(() => LAYOUTS.map((l) => l.make()), []), steady = useMemo(() => theme || {}, [key])
  return <>
    {editor.brandUnset && <a className="set-brand" href={editor.urls.brand} target="_blank" rel="noreferrer"><b>Set up your brand</b><span>Logo, colors and fonts</span></a>}
    <h2>Blocks</h2>
    <div className="blocks">{Object.entries(BLOCKS).map(([type, {label}]) =>
      <button key={type} type="button" className="block" onPointerDown={(e) => startDrag(editor, e, {make: () => [editor.fresh(type)], nested: type !== "columns", label})} onClick={() => editor.insert([editor.fresh(type)])}><Glyph type={type} /><span>{label}</span></button>)}</div>
    <h2>Layouts</h2>
    <div className="layouts" style={{"--paper": look.colors.paper}}>{LAYOUTS.map((l, i) =>
      <button key={l.id} type="button" className="layout" onPointerDown={(e) => startDrag(editor, e, {make: l.make, label: l.label})} onClick={() => editor.insert(l.make(), null, `Added ${l.label.toLowerCase()}`)}><Thumb blocks={previews[i]} theme={steady} brand={brand} mjml={mjml} /><span>{l.label}</span></button>)}</div>
  </>
}

const excerpt = (b, person) => b.type === "image" ? b.props.alt : b.type === "columns" ? `${b.columns.length} columns` : reads(b.props.text || b.props.reason, person)

function Outline() {
  const editor = useEditor(), {selected, also} = editor.state
  const item = (b) => <li key={b.id}>
    <button type="button" aria-current={b.id === selected || also.includes(b.id) || undefined} onClick={(e) => { if (e.shiftKey) editor.addAbout(b.id); else editor.select(b.id); editor.reveal(b.id) }} onDoubleClick={() => BLOCKS[b.type].text && editor.select(b.id, {text: true})}><b>{BLOCKS[b.type].label}</b><span>{excerpt(b, editor.state.person.values).slice(0, 60)}</span></button>
    {b.columns && <ol>{b.columns.map((list, i) => <li key={i} className="column"><span>Column {i + 1}</span>{list.length ? <ol>{list.map(item)}</ol> : <span className="note">Empty</span>}</li>)}</ol>}
  </li>
  const hit = editor.hit, writable = hit && BLOCKS[hit.block.type].text
  return <>
    <p className="unseen" id="outline-help">Alt with the up and down arrows moves a block. Delete removes it.</p>
    <ol className="outline" aria-describedby="outline-help">{editor.doc.blocks.map(item)}</ol>
    {writable && <button type="button" className="btn tiny" onClick={() => editor.select(hit.block.id, {text: true})}>Edit text</button>}
  </>
}

function Look() {
  const editor = useEditor(), {look, doc} = editor, id = useId()
  const number = (label, value, min, max, patch) => <NumberField key={label} field={{label, min, max, unit: "px"}} value={value} onSet={(v) => editor.setTheme(patch(v), `Changed ${label.toLowerCase()}`)} />
  const font = (key, label) => <div className="field"><span><label htmlFor={id + key}>{label}</label></span>
    <select id={id + key} value={look.fonts[key]} onChange={(e) => editor.setTheme({fonts: {[key]: e.target.value}}, `Changed the ${label.toLowerCase()}`)}><FontOptions /></select></div>
  return <>
    <p className="note">This email only. {editor.urls.brand && <a href={editor.urls.brand} target="_blank" rel="noreferrer">Edit your brand</a>}</p>
    {Object.keys(doc.theme || {}).length > 0 && <div className="look-actions"><button type="button" className="btn tiny" onClick={() => editor.resetTheme()}>Reset to brand</button>
      {editor.urls.brand && <button type="button" className="btn tiny" disabled={editor.state.savingBrand} onClick={() => editor.saveToBrand()}>Save to brand</button>}</div>}
    <h2>Colors</h2>
    <div className="colors">{COLOR_ROLES.map(([role, label]) => <label className="color-row" key={role}>
      <input type="color" value={look.colors[role]} onChange={(e) => editor.setColor(role, e.target.value, label)} />
      <i style={{background: look.colors[role]}} /><i className="dk" style={{background: roleHex(look, role, {dark: true})}} title="Dark mode" /><span>{label}</span><code>{look.colors[role]}</code></label>)}</div>
    <h2>Type</h2>{font("heading", "Heading font")}
    <div className="field"><Seg wide label="Heading weight" value={look.headingWeight} options={HEADING_WEIGHTS.map(([w, name]) => [w, `${name} headings`])} onPick={(headingWeight) => editor.setTheme({headingWeight}, "Changed the heading weight")} /></div>
    {font("body", "Body font")}
    <FontNote fonts={look.fonts} similar={editor.state.similarFonts} onPick={(similarFonts) => editor.view({similarFonts})} />
    {number("Heading 1", look.sizes.h1, 20, 72, (v) => ({sizes: {h1: v}}))}{number("Heading 2", look.sizes.h2, 16, 56, (v) => ({sizes: {h2: v}}))}{number("Heading 3", look.sizes.h3, 14, 40, (v) => ({sizes: {h3: v}}))}{number("Body text", look.sizes.body, 13, 22, (v) => ({sizes: {body: v}}))}
    <h2>Buttons</h2>{number("Corner radius", look.button.radius, 0, 40, (v) => ({button: {radius: v}}))}{number("Height padding", look.button.padV, 6, 28, (v) => ({button: {padV: v}}))}{number("Side padding", look.button.padH, 10, 60, (v) => ({button: {padH: v}}))}
    <h2>Footer address</h2><p className="note">{look.address || "Required by law."} <a href={editor.urls.address} target="_blank" rel="noreferrer">{look.address ? "Edit" : "Add address"}</a></p>
  </>
}

/* ---------- Right ---------- */

function Design() {
  const editor = useEditor(), {hit, state: {phone, issues}} = editor
  if (!hit) return <>
    <h2>No block selected</h2>
    <IssueGroups issues={issues} />
  </>
  const {block, parent} = hit, def = BLOCKS[block.type], fields = fieldsOf(block.type), props = {block, key: block.id}
  const applies = (f) => !f.when || f.when(block, editor.look)
  const content = Object.entries(fields.props).filter(([, f]) => f.type !== "richtext" && applies(f))
  const shown = ([k, f]) => applies(f) && (!phone || f.mobile || k === "stack") && !(k === "ratio" && block.columns.length > 2)
  const style = Object.entries(def.style).filter(shown), space = Object.entries(fields.style).filter(([k]) => /^pad(Top|Bottom)$/.test(k))
  const control = (group, everywhere) => ([k, f]) => <Control {...props} key={block.id + k} group={group} name={k} field={f} everywhere={everywhere?.(k)} />
  const holdsFooter = [block, ...(block.columns || []).flat()].some((b) => b.type === "footer")
  return <>
    <div className="crumb">{parent && <button type="button" className="link" onClick={() => editor.select(parent.block.id)}>Columns</button>}<strong>{def.label}</strong></div>
    {phone && !holdsFooter && <ToggleField label="Hide on phones" value={block.mobile?.hidden} onSet={(on) => editor.edit([{op: "update", id: block.id, mobile: {hidden: on || null}}], {label: `${on ? "Hid" : "Showed"} the ${def.label.toLowerCase()} on phones`})} />}
    {content.length > 0 && <><h2>Content</h2>{content.map(control("props"))}</>}
    {block.type === "columns" && <div className="field"><span>Columns</span><Seg wide label="Columns" value={block.columns.length} options={[2, 3, 4].map((n) => [n, String(n)])} onPick={(n) => editor.setColumns(block, n)} /></div>}
    {style.length > 0 && <><h2>{phone ? "Style on phones" : "Style"}</h2>{style.map(control("style", (k) => k === "stack"))}</>}
    {!parent && !phone && control("style")(["bg", fields.style.bg])}
    <h2>{phone ? "Space on phones" : "Space"}</h2>{space.map(control("style"))}
  </>
}

// A row for each thing: what it is, what to do when that isn't clear, and a
// press goes there. `steps` are what the team still has to set up.
export function Issues({issues, steps = []}) {
  const editor = useEditor()
  return <ul className="checks">
    {issues.map((i, n) => <li key={i.title + i.id + n}>{i.title === "No postal address"
      ? <a className="check" href={editor.urls.address} target="_blank" rel="noreferrer"><Issue {...i} go /></a>
      : i.id || LEADS.includes(i.title) ? <button type="button" className="check" onClick={() => editor.goTo(i)}><Issue {...i} go /></button>
      : <div className="check"><Issue {...i} /></div>}</li>)}
    {steps.map(({key, text, url}) => <li key={key}>{url
      ? <a className="check" href={url} target="_blank" rel="noreferrer"><Issue level="stop" title={capital(text)} go /></a>
      : <div className="check"><Issue level="stop" title={capital(text)} /></div>}</li>)}</ul>
}
// Problems of the whole email that still have a place to fix them.
const LEADS = ["No subject", "No unsubscribe link"]
const capital = (s) => s[0].toUpperCase() + s.slice(1)

const LEVELS = [["stop", "Fix before sending"], ["fix", "Suggestions"]]
const IssueGroups = ({issues}) => LEVELS.map(([level, label]) => [level, label, issues.filter((i) => i.level === level)]).filter(([, , some]) => some.length)
  .map(([level, label, some]) => <Fragment key={level}><h2>{label}</h2><Issues issues={some} /></Fragment>)
function Checks() {
  const {state: {issues}} = useEditor()
  return issues.length ? <IssueGroups issues={issues} /> : <h2>No problems found</h2>
}

const ago = (t) => { const s = Math.round((Date.now() - t) / 1000); return s < 5 ? "now" : s < 60 ? `${s} s ago` : s < 3600 ? `${Math.round(s / 60)} min ago` : new Date(t).toLocaleTimeString([], {hour: "numeric", minute: "2-digit"}) }
function Versions() {
  const editor = useEditor(), {entries, index} = editor.history, [, tick] = useState(0)
  useEffect(() => { const t = setInterval(() => tick((n) => n + 1), 10000); return () => clearInterval(t) }, [])
  return <ol className="versions" reversed>{entries.map((e, i) => <li key={i} className={i === index ? "now" : i > index ? "ahead" : ""} aria-current={i === index || undefined}><span className="v-label">{e.label}</span><span className="v-meta">{ago(e.at)}</span>
      {i !== index && <button type="button" className="link" aria-label={`Restore: ${e.label}`} onClick={() => editor.restore(i)}>Restore</button>}</li>).reverse()}</ol>
}
export const labelOf = (editor, id) => BLOCKS[find(editor.doc, id)?.block.type]?.label
