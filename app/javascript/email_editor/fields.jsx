// One control for each kind of setting a block can have. The kinds come from
// the block definitions, so a new setting needs nothing here.
import {useEffect, useId, useRef, useState} from "react"
import {COLOR_ROLES, roleHex} from "../email_blocks/brand.js"
import {resolve} from "../email_blocks/compile.js"
import {heldFor} from "../email_blocks/checks.js"
import {ANY_SITE, fixedSite, hasTag} from "../email_blocks/document.js"
import {Seg, Svg, useEditor} from "./parts.jsx"

const ALIGN = {left: "M2 4h12M2 8h7M2 12h10", center: "M2 4h12M4.5 8h7M3 12h10", right: "M2 4h12M7 8h7M4 12h10"}

// Text that is applied on Enter or when you leave the field.
export function DraftInput({value, onApply, ...rest}) {
  const [draft, setDraft] = useState(value)
  useEffect(() => setDraft(value), [value])
  const apply = () => { if (draft !== value && onApply(draft) === false) setDraft(value) }
  return <input type="text" {...rest} value={draft} data-draft={draft === value ? undefined : true} onChange={(e) => setDraft(e.target.value)} onBlur={apply}
    onKeyDown={(e) => { if (e.key === "Enter") apply(); if (e.key === "Escape" && draft !== value) { e.preventDefault(); e.stopPropagation(); setDraft(value) } rest.onKeyDown?.(e) }} />
}

export const Reset = ({label, title, onClick}) => <button type="button" className="own" title={title} aria-label={`Reset ${label.toLowerCase()}`} onClick={onClick}>Reset</button>

export function NumberField({field, value, onSet, reset}) {
  const id = useId(), {label, min, max, unit, step = 1} = field
  const put = (v) => { const n = Math.min(max, Math.max(min, +(+v).toFixed(2))); if (String(v).trim() === "" || Number.isNaN(n)) return false; if (n !== +value) onSet(n); return n === +v }
  const arrows = (e) => { const by = {ArrowUp: 1, ArrowDown: -1}[e.key]; if (by) { e.preventDefault(); put(+e.target.value + by * step * (e.shiftKey ? 10 : 1)) } }
  return <div className="field num"><span><label htmlFor={id}>{label}</label>{reset}</span>
    <span className="unit"><DraftInput id={id} inputMode="decimal" value={String(value)} onApply={put} onKeyDown={arrows} />{unit && <em aria-hidden="true">{unit}</em>}</span></div>
}

export function ToggleField({label, value, onSet, reset}) {
  const id = useId()
  return <div className="field toggle"><span><label htmlFor={id}>{label}</label>{reset}</span><input id={id} type="checkbox" checked={!!value} onChange={(e) => onSet(e.target.checked)} /></div>
}

function TextField({field, value, onSet, onType}) {
  const id = useId(), url = field.type === "url", help = field.help && `${id}-help`
  const apply = (raw) => { const v = raw.trim(); return onSet(url && v && !/^[a-z]+:|^\{[{%]/i.test(v) ? /^[^\s@/]+@[^\s@/]+$/.test(v) ? `mailto:${v}` : `https://${v}` : v) }
  return <div className="field"><span><label htmlFor={id}>{field.label}</label></span>
    {url ? <DraftInput id={id} inputMode="url" placeholder="https://" value={value || ""} onApply={apply} aria-describedby={help} />
      : <input id={id} type="text" value={value || ""} maxLength={field.max} onChange={(e) => onType(e.target.value)} aria-describedby={help} />}
    {field.help && <small id={help}>{field.help}</small>}</div>
}

function ColorField({field, value, onSet, reset}) {
  const editor = useEditor(), id = useId(), {look, state} = editor
  const roles = [...(field.allowNone ? [["none", "None"]] : []), ...COLOR_ROLES.filter(([r]) => r !== "canvas")]
  const paint = (role) => role === "none" ? undefined : {background: roleHex(look, role, {dark: state.dark, fill: field.label === "Background"})}
  return <div className="field color"><span><span id={id}>{field.label}</span>{reset}<DraftInput className="hex" placeholder="#hex" aria-label={`${field.label}, your own color`} value={value?.startsWith("#") ? value : ""} onApply={(v) => { v = v.trim(); return onSet(v ? (v[0] === "#" ? v : `#${v}`).toLowerCase() : null) }} /></span>
    <div className="swatches" role="group" aria-labelledby={id}>{roles.map(([role, label]) => <button key={role} type="button" className={role === "none" ? "none" : undefined} style={paint(role)} title={label} aria-label={label} aria-pressed={value === role || (!value && role === "none")} onClick={() => onSet(role === "none" ? null : role)} />)}</div></div>
}

function ImageField({block, field, value, onSet: save}) {
  // Whatever someone puts in here themselves is a picture they said yes to.
  const editor = useEditor(), onSet = (v) => { if (save(v) === false) return false; if (v) editor.accept(v) }
  const {images} = editor.state, waiting = value && !editor.shows(value), held = waiting && Object.hasOwn(editor.held, value), picker = useRef(null), id = useId()
  const [busy, setBusy] = useState(false), [problem, setProblem] = useState(null), [over, setOver] = useState(false)
  const take = async (file) => {
    if (!file) return
    setBusy(true); setProblem(null)
    try { onSet(await editor.upload(file)) } catch (e) { setProblem(e.message) } finally { setBusy(false) }
  }
  return <div className="field"><span id={id}>{field.label}</span>
    <div className={over ? "drop-zone over" : "drop-zone"} onDragOver={(e) => { e.preventDefault(); setOver(true) }} onDragLeave={() => setOver(false)} onDrop={(e) => { e.preventDefault(); setOver(false); take(e.dataTransfer.files[0]) }}>
      <button type="button" className="btn tiny" disabled={busy} aria-describedby={id} onClick={() => picker.current.click()}>{busy ? "Uploading" : value ? "Replace" : "Upload"}</button>
      <span>{busy ? "One moment" : "or drop a picture here"}</span>
      <input ref={picker} type="file" accept="image/*" hidden aria-label="Upload a picture" onChange={(e) => { take(e.target.files[0]); e.target.value = "" }} />
    </div>
    {waiting && <div className="waiting"><p>{held ? `${heldFor(editor.held[value])} Take that out, or use another picture.` : "This picture is waiting for you. Nothing loads it, and the email can’t be sent, until you choose."}</p><code>{value}</code>
      <div className="row">{!held && <button type="button" className="btn tiny primary" onClick={() => editor.accept(value)}>Use it</button>}<button type="button" className="btn tiny" onClick={() => editor.removePicture(block.id)}>Remove</button></div></div>}
    {problem && <p className="problem" role="alert">{problem}</p>}
    <DraftInput inputMode="url" placeholder="or paste an address, https://" aria-label="Picture address" value={value || ""} onApply={(v) => onSet(v.trim())} />
    {value && hasTag(value) && !fixedSite(value) && <p className="quiet">{ANY_SITE}</p>}
    {images.length > 0 && <div className="photos" role="group" aria-label="Pictures you have used">{images.map(({url, name}) =>
      <button key={url} type="button" aria-pressed={url === value} aria-label={name || "Picture"} title={name} onClick={() => onSet(url)}><img src={url} alt="" loading="lazy" /></button>)}</div>}
  </div>
}

function LinksField({field, value = [], onSet}) {
  const put = (i, j, v) => onSet(value.map((l, n) => n === i ? l.map((x, m) => m === j ? v : x) : l))
  const address = (v) => { v = v.trim(); return /^[a-z]+:/i.test(v) ? v : `https://${v}` }
  return <div className="field" role="group" aria-label={field.label}><span>{field.label}</span>
    {value.map(([text, url], i) => <div className="link-row" key={i}>
      <DraftInput aria-label={`Link ${i + 1} label`} value={text} onApply={(v) => put(i, 0, v)} />
      <DraftInput aria-label={`Link ${i + 1} address`} inputMode="url" value={url} onApply={(v) => put(i, 1, address(v))} />
      <button type="button" className="link quiet" aria-label={`Remove ${text}`} onClick={() => onSet(value.filter((_, n) => n !== i))}>Remove</button></div>)}
    {value.length < 12 && <button type="button" className="link" onClick={() => onSet([...value, ["New link", "https://"]])}>Add a link</button>}</div>
}

// A block's setting. On the phone layout, style changes are kept for phones
// only, except `everywhere` ones that have no phone version.
export function Control({block, group, name, field, everywhere = false}) {
  const editor = useEditor(), phones = editor.state.phone && group === "style" && !everywhere, label = field.label
  const own = phones ? block.mobile?.[name] !== undefined : group === "style" && block.style[name] !== undefined
  const value = group === "props" ? block.props[name] : phones && own ? block.mobile[name] : resolve(block, editor.look)[name]
  const set = (v, merge = null) => editor.edit([{op: "update", id: block.id, [phones ? "mobile" : group]: {[name]: v}}], {label: `Changed ${label.toLowerCase()}${phones ? " on phones" : ""}`, merge})
  const reset = own && <Reset label={label} title={phones ? "Different on phones. Go back to the same as on computers." : "Changed here. Go back to the look."} onClick={() => set(null)} />
  const id = useId()
  switch (field.type) {
    case "number": return <NumberField field={field} value={value} onSet={set} reset={reset} />
    case "toggle": return <ToggleField label={label} value={value} onSet={set} reset={reset} />
    case "color": return <ColorField field={field} value={value} onSet={set} reset={reset} />
    case "image": return <ImageField block={block} field={field} value={value} onSet={set} />
    case "links": return <LinksField field={field} value={value} onSet={set} />
    case "seg": return <div className="field"><span><span id={id}>{label}</span>{reset}</span><Seg wide labelledBy={id} value={value} onPick={(v) => set(v)}
      options={field.options.map(([v, text]) => [v, text, name === "align" && <Svg><path d={ALIGN[v]} /></Svg>])} /></div>
    default: return <TextField field={field} value={value} onSet={set} onType={(v) => set(v, `field-${block.id}-${name}`)} />
  }
}
