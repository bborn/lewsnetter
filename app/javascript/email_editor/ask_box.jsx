// The small box by the chosen block: ask the agent for a change, or set the
// few things people change most. It never takes the focus by itself.
import {useLayoutEffect, useRef, useState} from "react"
import {BLOCKS} from "../email_blocks/registry.js"
import {resolve} from "../email_blocks/compile.js"
import {Seg, Svg, useEditor} from "./parts.jsx"
import {Control} from "./fields.jsx"

// Words are changed in the email itself, so their box holds only the question
// and stays out of the way of what comes below.
const QUICK = {
  logo: ["style.width", "style.align"],
  image: ["props.alt", "props.href", "style.width"],
  button: ["props.href", "shape", "style.fill"],
  columns: ["style.ratio", "style.valign", "style.gap"],
  divider: ["style.color", "style.width"],
  social: ["style.align", "style.size"]
}
const SHAPES = [["square", "Square"], ["rounded", "Rounded"], ["pill", "Pill"]]

export const Send = () => <Svg><path d="M8 13V3.5M3.8 7.5 8 3.3l4.2 4.2" strokeWidth="1.8" /></Svg>

export function AskLine({label = "Ask the agent about this"}) {
  const editor = useEditor(), {status} = editor.state.agent, [text, setText] = useState(""), working = status === "working"
  const send = (e) => { e.preventDefault(); if (!text.trim() || working) return; editor.ask(text); setText("") }
  return <form className="ask-line" onSubmit={send}>
    <textarea id="ask-here" rows="1" maxLength="8000" aria-label={label} placeholder={working ? "The agent is working" : "What should change here?"} value={text} onChange={(e) => setText(e.target.value)}
      onKeyDown={(e) => { if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) send(e); if (e.key === "Escape") { e.stopPropagation(); editor.canvas.frame.contentWindow.focus() } }} />
    <button className="send" aria-label="Send" title="Send (Enter)" disabled={!text.trim() || working}><Send /></button>
  </form>
}

function Shape({block}) {
  const editor = useEditor(), usual = editor.look.button.radius, now = resolve(block, editor.look).radius
  const set = (shape) => editor.edit([{op: "update", id: block.id, style: {radius: {square: 0, pill: 40, rounded: usual > 0 && usual < 24 ? null : 8}[shape]}}], {label: "Changed the button’s shape"})
  return <div className="field"><span>Shape</span><Seg wide label="Shape" value={now === 0 ? "square" : now >= 24 ? "pill" : "rounded"} options={SHAPES} onPick={set} /></div>
}

export function BoxInside() {
  const editor = useEditor(), {hit, page, state} = editor
  if (!hit) return null
  const {block} = hit, def = BLOCKS[block.type]
  const fieldOf = (group, name) => def[group === "props" ? "content" : "style"][name]
  const quick = (QUICK[block.type] || []).map((path) => path.split(".")).filter(([group, name]) => group === "shape" || !fieldOf(group, name).when || fieldOf(group, name).when(block, editor.look))
  const asks = page.agent.ready && !editor.agent.out
  if (!asks && !quick.length && !state.small) return null
  return <>
    {asks && <AskLine label={`Ask the agent about the ${def.label.toLowerCase()}`} />}
    {(quick.length > 0 || state.small) && <div className="quick-set">{quick.map(([group, name]) => group === "shape" ? <Shape key="shape" block={block} />
      : <Control key={block.id + name} block={block} group={group} name={name} field={fieldOf(group, name)} />)}
      <button type="button" className="link" onClick={() => editor.openPanel("block")}>All settings</button></div>}
  </>
}

// Under the block. Above its tools when there is no room below.
export function AskBox({rect}) {
  const editor = useEditor(), ref = useRef(null), id = editor.state.selected, side = useRef({})
  useLayoutEffect(() => {
    const el = ref.current, stage = document.querySelector(".stage").getBoundingClientRect(), paper = editor.canvas.frame.getBoundingClientRect(), h = el.offsetHeight
    // It stays on the side it opened on, so it doesn't jump while someone types.
    if (side.current.id !== id) side.current = {id, above: paper.top + rect.y + rect.h + 16 + h > stage.bottom - 8 && paper.top + rect.y - 56 - h > stage.top}
    el.style.top = `${side.current.above ? rect.y - 54 - h : rect.y + rect.h + 14}px`
    el.style.left = `${Math.max(8, Math.min(rect.x, paper.width - el.offsetWidth - 8))}px`
  })
  // Without an agent there is nothing in it for a text. An empty box would be a
  // line across the block below, and take the presses there.
  return <div className="ask-box" ref={ref} role="group" aria-label="Change this block"><BoxInside /></div>
}
