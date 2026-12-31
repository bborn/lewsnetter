// Small pieces the panels share.
import {createContext, useContext, useEffect, useLayoutEffect, useRef, useSyncExternalStore} from "react"
import {createPortal} from "react-dom"
import {toHtml} from "../email_blocks/compile.js"
import {asset} from "./canvas.js"

const Context = createContext(null)
export const EditorProvider = Context.Provider
// The editor, and a redraw whenever its state changes.
export function useEditor() {
  const editor = useContext(Context)
  useSyncExternalStore(editor.subscribe, editor.snapshot)
  return editor
}

const line = (x, y, w, sw = 2) => <path key={`${x}.${y}`} d={`M${x} ${y}h${w}`} strokeWidth={sw} />
// Small wireframes for the block picker.
const GLYPH = {
  logo: line(14, 13, 20, 4), heading: [line(6, 10, 30, 5), line(6, 18, 18, 5)],
  text: [line(6, 6, 36), line(6, 11, 36), line(6, 16, 36), line(6, 21, 20)],
  image: <><rect x="6" y="3" width="36" height="20" rx="1.5" /><path d="M8 21l10-9 7 6 6-5 9 8" /></>,
  button: <rect x="11" y="7" width="26" height="12" rx="2" fill="currentColor" stroke="none" />,
  columns: <><rect x="5" y="3" width="17" height="20" rx="1.5" /><rect x="26" y="3" width="17" height="20" rx="1.5" /></>,
  quote: <><path d="M8 4v18" strokeWidth="2.5" />{line(14, 8, 26)}{line(14, 14, 26)}{line(14, 20, 12)}</>,
  coupon: <><rect x="8" y="5" width="32" height="16" rx="1.5" strokeDasharray="3 2.5" />{line(15, 13, 18, 3)}</>,
  divider: line(5, 13, 38, 1.5), social: [line(5, 13, 10), line(19, 13, 10), line(33, 13, 10)],
  footer: [line(12, 8, 24, 1.5), line(8, 13, 32, 1.5), line(18, 18, 12, 1.5)]
}
export const Svg = ({w = 16, h = w, children}) => <svg width={w} height={h} viewBox={`0 0 ${w} ${h}`} fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden="true">{children}</svg>
// A thing to fix, inside its row. The shape says how bad it is too, not only the
// color: a filled circle stops a send, a triangle doesn't.
const LEVEL = {
  stop: <><circle cx="8" cy="8" r="7" fill="currentColor" stroke="none" /><path d="M8 4.5v4.2M8 10.6v1" stroke="#fff" /></>,
  fix: <><path d="M8 2.2 14.5 13.5h-13z" strokeLinejoin="round" /><path d="M8 6.5v3.2M8 11.2v.8" /></>
}
export const Issue = ({level, title, detail, go}) => <>
  <span className={`level ${level}`}><Svg>{LEVEL[level]}</Svg></span><span className="what"><b>{title}</b>{detail && <span>{detail}</span>}</span>
  {go && <span className="to"><Svg><path d="M6 3.5 10.5 8 6 12.5" /></Svg></span>}</>
export const Glyph = ({type}) => <Svg w={48} h={26}>{GLYPH[type]}</Svg>

export const Seg = ({label, labelledBy, options, value, onPick, wide}) =>
  <div className={wide ? "seg wide" : "seg"} role="group" aria-label={label} aria-labelledby={labelledBy}>
    {options.map(([v, text, face]) => <button key={String(v)} type="button" aria-pressed={v === value} aria-label={face ? text : undefined} title={face ? text : undefined} onClick={() => onPick(v)}>{face || text}</button>)}
  </div>

// Tabs with one stop for the Tab key and arrows between them.
export function Tabs({label, name, tabs, value, onChange, children}) {
  const {state, update} = useBound(), scroller = useRef(null)
  const key = (e) => {
    const at = tabs.findIndex(([k]) => k === value), to = {ArrowRight: at + 1, ArrowLeft: at - 1, Home: 0, End: tabs.length - 1}[e.key]
    if (to === undefined) return
    e.preventDefault(); const [next] = tabs[(to + tabs.length) % tabs.length]
    onChange(next); document.getElementById(`${name}-tab-${next}`)?.focus()
  }
  return <>
    <div className="tabs">
      <div role="tablist" aria-label={label} onKeyDown={key}>
        {tabs.map(([k, text]) => <button key={k} id={`${name}-tab-${k}`} type="button" role="tab" aria-selected={k === value} aria-controls={`${name}-panel`} tabIndex={k === value ? 0 : -1} onClick={() => onChange(k)}>{text}</button>)}
      </div>
      {state.small && <button type="button" className="done" onClick={() => update({sheet: null})}>Done</button>}
    </div>
    <div className="panel" id={`${name}-panel`} role="tabpanel" aria-labelledby={`${name}-tab-${value}`} ref={scroller} key={value}>{children}</div>
  </>
}
const useBound = () => { const editor = useEditor(); return {state: editor.state, update: (p) => editor.update(p)} }

// A live, shrunken email. The shadow root keeps its styles in.
export function Thumb({blocks, theme, brand, mjml}) {
  const host = useRef(null)
  useEffect(() => {
    let gone = false
    toHtml(mjml, {v: 1, theme, blocks}, brand, {preview: true, asset, person: {}}).then(({html}) => {
      if (gone || !host.current) return
      const root = host.current.shadowRoot || host.current.attachShadow({mode: "open"}), next = new DOMParser().parseFromString(html, "text/html")
      const style = (css) => Object.assign(document.createElement("style"), {textContent: css}), page = document.createElement("div")
      page.className = "w"; page.innerHTML = next.body.innerHTML
      page.querySelectorAll("a").forEach((a) => a.removeAttribute("href"))
      root.replaceChildren(
        style(":host{display:block;overflow:hidden}.w{width:600px;zoom:var(--zoom,.4);pointer-events:none;text-align:left}.mj-column-per-100{width:100%!important}"),
        ...[...next.querySelectorAll("style")].map((s) => style(s.textContent.replace(/@media only screen and \(min-width:480px\)/g, "@media all"))), page)
    })
    return () => { gone = true }
  }, [blocks, theme, brand, mjml])
  return <div className="thumb" ref={host} aria-hidden="true" />
}

// One popover at a time, next to whatever opened it. Focus goes in, and Escape
// or closing gives it back.
export function Popover({label, children}) {
  const editor = useEditor(), {pop} = editor.state, box = useRef(null)
  useLayoutEffect(() => {
    const p = box.current, r = pop.rect
    p.style.left = `${Math.max(8, Math.min(r.left, innerWidth - p.offsetWidth - 8))}px`
    p.style.top = `${r.bottom + 6 + p.offsetHeight > innerHeight ? Math.max(8, r.top - p.offsetHeight - 6) : r.bottom + 6}px`
  })
  useEffect(() => {
    (box.current.querySelector("input,select") || box.current.querySelector("button"))?.focus()
    const outside = (e) => { if (!box.current?.contains(e.target)) editor.closePop() }
    addEventListener("mousedown", outside, true)
    return () => removeEventListener("mousedown", outside, true)
  }, [editor])
  return createPortal(<div className="pop" role="dialog" aria-label={label} ref={box}>{children}</div>, document.body)
}

export function Dialog({label, onClose, children}) {
  const box = useRef(null)
  useEffect(() => { const d = box.current; d.showModal(); return () => d.close() }, [])
  return <dialog className="review" aria-label={label} ref={box} onCancel={(e) => { e.preventDefault(); onClose?.() }}>{children}</dialog>
}
