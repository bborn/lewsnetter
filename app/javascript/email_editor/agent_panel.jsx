// The Agent tab: the conversation, what the agent did, and the box to write in.
import {Fragment, useEffect, useRef} from "react"
import {BLOCKS} from "../email_blocks/registry.js"
import {reads} from "../email_blocks/markup.js"
import {useEditor} from "./parts.jsx"

const STEPS = {
  emails_read: "Read the email", emails_edit: "Changed the email", emails_preview: "Read it as a subscriber would", emails_block_guide: "Looked up what blocks can do",
  brand_get: "Looked at your brand", brand_update: "Changed your brand", campaigns_list: "Looked at your other emails", team_custom_attribute_schema: "Looked at what you know about your subscribers"
}
const IDEAS = ["Make this email shorter", "Suggest three subject lines", "Check the wording and fix mistakes"]

export function AgentPanel() {
  const editor = useEditor(), {agent, state, page, hit} = editor, {items, status, asked, problem, draft} = state.agent, end = useRef(null), near = useRef(true)
  const working = status === "working", last = items.at(-1)
  useEffect(() => { if (near.current) end.current?.scrollTo({top: end.current.scrollHeight}) }, [items, asked, working, state.sheet])
  if (!page.agent.ready) return <p className="note">The agent writes and changes emails when you ask it to. Whoever runs this app can turn it on by adding an AI provider’s key.</p>
  const send = (e) => { e?.preventDefault(); near.current = true; agent.send() }
  return <div className="agent">
    <div className="talk" ref={end} role="log" aria-label="Conversation" aria-busy={working} onScroll={(e) => { const t = e.currentTarget; near.current = t.scrollHeight - t.scrollTop - t.clientHeight < 60 }}>
      {items.length === 0 && !asked && <div className="start"><p className="note">Say what this email is for, or what to change. You see each change as it happens, and one click undoes them all.</p>
        <div className="ideas">{IDEAS.map((text) => <button key={text} type="button" onClick={() => agent.send(text)}>{text}</button>)}</div></div>}
      {items.map((item) => <Item key={item.who + item.id} item={item} working={working} />)}
      {asked && <p className="you">{asked}</p>}
      {working && !(last?.who === "agent" && last.text && !asked) && !last?.busy && <p className="busy">Working</p>}
    </div>
    <form className="compose" onSubmit={send}>
      {page.status === "scheduled" && <p className="note">This email is scheduled, so the agent can’t change it. Take it off the schedule first.</p>}
      {problem && <p className="problem" role="alert">{problem}</p>}
      {hit && <p className="about"><span>About the {BLOCKS[hit.block.type].label.toLowerCase()}{hit.block.props.text ? `: ${reads(hit.block.props.text).slice(0, 60)}` : ""}</span><button type="button" className="link" aria-label="Talk about the whole email" onClick={() => editor.select(null)}>Clear</button></p>}
      <textarea id="agent-message" aria-label="Message to the agent" rows="2" maxLength="8000" placeholder={hit ? "What should change here?" : "What should this email say?"} value={draft} onChange={(e) => agent.write(e.target.value)}
        onKeyDown={(e) => { if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) send(e) }} />
      <div className="row">{items.length > 0 && !working ? <button type="button" className="link" onClick={() => agent.startOver()}>Start over</button> : <span />}
        {working ? <button key="stop" type="button" className="btn tiny" onClick={() => agent.stop()}>Stop</button> : <button key="send" className="btn tiny primary" disabled={!draft.trim()}>Send</button>}</div>
    </form>
  </div>
}

function Item({item, working}) {
  const editor = useEditor()
  if (item.who === "you") return <p className="you">{item.text}</p>
  if (item.who === "agent") return item.text ? <div className="says"><Words text={item.text} /></div> : null
  if (item.who === "step") return <p className={`step${item.name === "emails_edit" ? " edit" : ""}${item.busy ? " busy" : ""}`}>{item.label || STEPS[item.name] || "Looked something up"}</p>
  if (item.who === "ask") return <div className="ask"><p>{item.text}?</p><div className="row"><button type="button" className="btn tiny primary" disabled={working} onClick={() => editor.agent.answer(item.id, true)}>Yes, do it</button><button type="button" className="btn tiny" disabled={working} onClick={() => editor.agent.answer(item.id, false)}>No</button></div></div>
  const undo = editor.canUndoTurn(item.id), said = item.limit ? "Stopped after many steps. Tell it to carry on if it isn’t done." : item.stopped ? "Stopped" : ""
  return said || undo ? <p className="after">{said && <span>{said}</span>}{undo && <button type="button" className="link" onClick={() => editor.undoTurn(item.id)}>Undo these changes</button>}</p> : null
}

// The little formatting models use: paragraphs, lists, bold and code. Anything
// else shows as it was written.
function Words({text}) {
  const parts = []
  for (const line of text.split("\n")) {
    const [, mark, rest] = line.match(/^\s*([-*•]|\d+[.)])\s+(.*)/) || [], kind = mark ? /\d/.test(mark) ? "ol" : "ul" : "p", words = (mark ? rest : line.replace(/^#+\s+/, "")).trim()
    if (!words) { parts.push(null); continue }
    if (mark && parts.at(-1)?.kind === kind) parts.at(-1).lines.push(words); else parts.push({kind, lines: [words]})
  }
  return parts.filter(Boolean).map(({kind: Kind, lines}, i) => Kind === "p" ? <p key={i}><Inline text={lines[0]} /></p> : <Kind key={i}>{lines.map((l, n) => <li key={n}><Inline text={l} /></li>)}</Kind>)
}
const Inline = ({text}) => text.split(/(\*\*[^*]+\*\*|`[^`]+`)/).map((s, i) => /^\*\*.+\*\*$/.test(s) ? <strong key={i}>{s.slice(2, -2)}</strong> : /^`.+`$/.test(s) ? <code key={i}>{s.slice(1, -1)}</code> : <Fragment key={i}>{s}</Fragment>)
