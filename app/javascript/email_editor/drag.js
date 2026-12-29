// Dragging a block, or something from the Add panel, onto the email. `what` is
// {move: id} or {make, label, nested}: `nested` may go inside columns.
import {BLOCKS} from "../email_blocks/registry.js"
import {find} from "../email_blocks/document.js"
import {nameOf} from "./editor.js"

export function startDrag(editor, e, what) {
  if (e.button || editor.state.small) return
  const x0 = e.clientX, y0 = e.clientY, {canvas} = editor, stage = document.querySelector(".stage")
  const block = what.move && find(editor.doc, what.move).block, label = what.label || BLOCKS[block.type].label, nested = block ? block.type !== "columns" : what.nested
  let live = false, target = null, roll
  if (what.move) e.preventDefault()
  // The email's iframe would swallow the pointer.
  document.body.classList.add("arming")

  const move = (ev) => {
    if (!live) {
      if (Math.hypot(ev.clientX - x0, ev.clientY - y0) < 5) return
      live = true; document.body.classList.add("dragging")
      if (block) (canvas.doc.querySelector(`.top-${block.id}`) || canvas.node(block.id))?.classList.add("ghosted")
    }
    const s = stage.getBoundingClientRect(), show = () => {
      const f = canvas.frame.getBoundingClientRect(), over = ev.clientX > s.left && ev.clientX < s.right
      target = over ? canvas.dropAt(ev.clientX - f.left, ev.clientY - f.top, nested) : null
      editor.update({dragging: {label, x: ev.clientX, y: ev.clientY, target}})
    }
    cancelAnimationFrame(roll)
    const scroll = () => { const by = ev.clientY < s.top + 60 ? -9 : ev.clientY > s.bottom - 60 ? 9 : 0; show(); if (by && live) { stage.scrollTop += by; roll = requestAnimationFrame(scroll) } }
    scroll()
  }
  const end = (ev) => {
    cancelAnimationFrame(roll)
    removeEventListener("pointermove", move); removeEventListener("pointerup", end); removeEventListener("pointercancel", end); removeEventListener("keydown", escape, true)
    document.body.classList.remove("arming", "dragging")
    canvas.doc.querySelectorAll(".ghosted").forEach((n) => n.classList.remove("ghosted"))
    if (!live) return
    live = false
    editor.update({dragging: null})
    // The click that follows a drag is not a click.
    const swallow = (c) => { c.stopPropagation(); c.preventDefault() }
    addEventListener("click", swallow, true); setTimeout(() => removeEventListener("click", swallow, true))
    if (ev.type !== "pointerup" || !target) return
    if (block) editor.edit([{op: "move", id: block.id, to: target.to}], {label: `Moved ${nameOf(block)}`})
    else editor.insert(what.make(), target.to, `Added ${label.toLowerCase()}`)
  }
  const escape = (ev) => { if (ev.key === "Escape") { ev.preventDefault(); ev.stopPropagation(); end(ev) } }
  addEventListener("pointermove", move); addEventListener("pointerup", end); addEventListener("pointercancel", end); addEventListener("keydown", escape, true)
}
