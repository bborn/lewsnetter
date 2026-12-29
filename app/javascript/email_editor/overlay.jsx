// What the editor draws over the email: outlines, the block's tools, the grip,
// the plus between blocks, and the line where something will drop.
import {BLOCKS} from "../email_blocks/registry.js"
import {find} from "../email_blocks/document.js"
import {startDrag} from "./drag.js"
import {Svg, useEditor} from "./parts.jsx"
import {labelOf} from "./panels.jsx"
import {AskBox} from "./ask_box.jsx"

const box = (r) => ({left: r.x, top: r.y, width: r.w, height: r.h})

export function Overlay() {
  const editor = useEditor(), {canvas, doc} = editor, {selected, also, hovered, small, dragging, touched} = editor.state
  if (!canvas.host) return <div className="overlay" />
  const chosen = selected && canvas.rectOf(selected), under = hovered && hovered !== selected && !also.includes(hovered) && !dragging && !small && canvas.rectOf(hovered)
  const near = find(doc, hovered || selected), top = near && (near.parent?.block || near.block), index = doc.blocks.indexOf(top), around = top && !dragging && !small && canvas.rectOf(top.id)
  return <div className="overlay">
    {touched.map((id) => [id, canvas.rectOf(id)]).map(([id, rect]) => rect && <div key={`t${id}`} className="touched" style={box(rect)} />)}
    {under && <div className="hov" style={box(under)}><span>{labelOf(editor, hovered)}</span></div>}
    {chosen && <div className="sel" style={box(chosen)} />}
    {also.map((id) => [id, canvas.rectOf(id)]).map(([id, rect]) => rect && <div key={`a${id}`} className="sel" style={box(rect)}><span>{labelOf(editor, id)}</span></div>)}
    {chosen && !small && !dragging && <Grip rect={chosen} />}
    {chosen && !small && !dragging && <BlockBar style={barAt(canvas, chosen)} />}
    {chosen && !small && !dragging && <AskBox rect={chosen} />}
    {around && [[around.y, index], [around.y + around.h, index + 1]].filter(([, at]) => at <= editor.body.length).map(([y, at]) =>
      <button key={at === index ? "above" : "below"} type="button" className="plus" style={{left: around.x + around.w / 2 - 11, top: y - 11}} title="Add a block here" aria-label={`Add a block ${at === index ? "above" : "below"}`} onClick={(e) => editor.openPop("add", e.currentTarget, {index: at})}><Svg><path d="M8 3v10M3 8h10" /></Svg></button>)}
    {dragging?.target && <div className="drop" style={{left: dragging.target.x, top: dragging.target.y - 1.5, width: dragging.target.w}} />}
  </div>
}

// Above the block, but never scrolled out of sight.
function barAt(canvas, r) {
  const stage = document.querySelector(".stage").getBoundingClientRect(), paper = canvas.frame.getBoundingClientRect()
  return {left: Math.max(0, r.x), top: Math.min(Math.max(r.y - 44, stage.top - paper.top + 8), r.y + r.h - 8)}
}

function Grip({rect}) {
  const editor = useEditor()
  return <div className="grip" style={{left: rect.x - 30, top: rect.y + Math.min(rect.h / 2, 60) - 14}} title="Drag to move. Alt with the arrow keys also works." onPointerDown={(e) => startDrag(editor, e, {move: editor.state.selected})}>
    <Svg><g fill="currentColor" stroke="none">{[3, 8, 13].flatMap((y) => [5, 11].map((x) => <circle key={`${x}.${y}`} cx={x} cy={y} r="1.3" />))}</g></Svg></div>
}

export function BlockBar({style}) {
  const editor = useEditor(), {hit, canvas, state} = editor
  if (!hit) return null
  const kind = BLOCKS[hit.block.type].text, rich = kind === "inline" || kind === "block", {text} = canvas
  const run = (f) => () => { const {text} = canvas; if (text?.commands) f(text.chain().focus()).run() }
  // Pressing a tool must not take the caret out of the text.
  const tool = (label, onClick, more = {}) => <button key={label} type="button" onMouseDown={(e) => e.preventDefault()} onClick={onClick} {...more}>{label}</button>
  const format = (label, mark, act, more = {}) => tool(label, act, {"aria-pressed": !!text?.isActive?.(mark), ...more})
  return <div className="blockbar" role="toolbar" aria-label={`${BLOCKS[hit.block.type].label} tools`} style={style}>
    {state.small && tool("Edit", () => editor.update({sheet: state.sheet === "box" ? null : "box"}), {className: "strong"})}
    {rich && <>
      {format("B", "bold", run((c) => c.toggleBold()), {className: "b", title: "Bold", "aria-label": "Bold"})}
      {format("I", "italic", run((c) => c.toggleItalic()), {className: "i", title: "Italic", "aria-label": "Italic"})}
      {format("Link", "link", (e) => editor.openPop("link", e.currentTarget))}
      {kind === "block" && format("List", "bulletList", run((c) => c.toggleBulletList()))}
      {tool("Personalize", (e) => editor.openPop("tags", e.currentTarget, {onInsert: (attrs) => canvas.text?.chain().focus().insertContent({type: "mergeTag", attrs}).run()}))}
      <i className="sep" /></>}
    {tool("Up", () => editor.nudge(-1), {title: "Move up (Alt ↑)"})}{tool("Down", () => editor.nudge(1), {title: "Move down (Alt ↓)"})}
    {tool("Duplicate", () => editor.duplicate())}{tool("Delete", () => editor.remove(), {className: "danger"})}
  </div>
}
