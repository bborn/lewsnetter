// The conversation beside the email: what was said, what the agent did, and the
// box to write in.
import {Fragment, useEffect, useRef} from "react"
import {BLOCKS} from "../email_blocks/registry.js"
import {reads, undash} from "../email_blocks/markup.js"
import {dashed} from "../email_blocks/agent.js"
import {find} from "../email_blocks/document.js"
import {ideas} from "./ideas.js"
import {Send} from "./ask_box.jsx"
import {Svg, useEditor} from "./parts.jsx"

const STEPS = {
  emails_read: "Read the email", emails_edit: "Changed the email", emails_preview: "Read it as a subscriber would", emails_block_guide: "Looked up what blocks can do",
  brand_get: "Looked at your brand", brand_update: "Changed your brand", campaigns_list: "Looked at your other emails", team_custom_attribute_schema: "Looked at what you know about your subscribers"
}
const hour = () => new Date().getHours()
const greeting = () => hour() < 5 || hour() > 17 ? "Good evening" : hour() < 12 ? "Good morning" : "Good afternoon"

export function Chat() {
  const editor = useEditor(), {agent, state, page} = editor, {items, status, asked, problem, draft, allowance} = state.agent, end = useRef(null), near = useRef(true), box = useRef(null)
  const working = status === "working", last = items.at(-1), empty = items.length === 0 && !asked, {ready} = page.agent
  useEffect(() => { if (near.current) end.current?.scrollTo({top: end.current.scrollHeight}) }, [items, asked, working])
  const dashes = dashed(editor.doc)
  const send = (e) => { e?.preventDefault(); near.current = true; agent.send() }
  const start = ({text, start}) => { if (!start) return agent.send(text); agent.write(start); setTimeout(() => { box.current.focus(); box.current.setSelectionRange(start.length, start.length) }) }
  return <aside className="chat" aria-label="Agent">
    <header><h2>Agent</h2>{items.length > 0 && !working && <button type="button" className="link" onClick={() => agent.startOver()}>Start over</button>}
      <button type="button" className="close" aria-label="Close the agent" onClick={() => editor.closeChat()}><Cross /></button></header>
    {!ready ? <p className="note off">The agent writes and changes emails when you ask it to. Whoever runs this app can turn it on by adding an AI provider’s key.</p> : <>
      <div className="talk" ref={end} role="log" aria-label="Conversation" aria-busy={working} onScroll={(e) => { const t = e.currentTarget; near.current = t.scrollHeight - t.scrollTop - t.clientHeight < 60 }}>
        {empty && <div className="start"><p className="hello">{greeting()}{page.you ? `, ${page.you}` : ""}.<br /><span>What should this email do?</span></p>
          {!agent.out && <div className="ideas">{ideas(editor.doc, state.issues).map((idea) => <button key={idea.text} type="button" onClick={() => start(idea)}>{idea.text}</button>)}</div>}</div>}
        {items.map((item) => <Item key={item.who + item.id} item={item} working={working} dashes={dashes} />)}
        {asked && <p className="you">{asked}</p>}
        {working && !(last?.who === "agent" && last.text && !asked) && !last?.busy && <p className="busy">Working</p>}
      </div>
      <form className="compose" onSubmit={send}>
        {page.status === "scheduled" && <p className="note">This email is scheduled, so the agent can’t change it. Take it off the schedule first.</p>}
        {allowance && <p className="note left-over" role="status">{allowance.message}{agent.out && " You can keep editing by hand."}{allowance.more && <> <a className="more" href={allowance.more}>Get more</a></>}{allowance.own_key && <> <a className="more" href={allowance.own_key}>Use your own key</a></>}</p>}
        {problem && problem !== allowance?.message && <p className="problem" role="alert">{problem}</p>}
        <div className="write"><About />
          <textarea ref={box} id="agent-message" aria-label="Message to the agent" rows="2" maxLength="8000" disabled={agent.out} placeholder={editor.about.length || state.line ? "What should change here?" : "Ask for a change, or say what the email is for"} value={draft} onChange={(e) => agent.write(e.target.value)}
            onKeyDown={(e) => { if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) send(e) }} />
          <div className="row"><span className="hint">{!state.small && editor.about.length === 1 ? "Shift-click a block to add it" : ""}</span>
            {working ? <button key="stop" type="button" className="btn tiny" onClick={() => agent.stop()}>Stop</button> : <button key="send" className="send" aria-label="Send" title="Send (Enter)" disabled={!draft.trim() || agent.out}><Send /></button>}</div></div>
      </form></>}
  </aside>
}
const Cross = () => <Svg w={14}><path d="M3 3l8 8M11 3l-8 8" /></Svg>

// What the next message is about, one tag each.
function About() {
  const editor = useEditor(), {line} = editor.state, tags = editor.about.map((id) => {
    const {block} = find(editor.doc, id), label = BLOCKS[block.type].label
    return [label, reads(block.props.text || block.props.alt || "", editor.state.person.values), () => editor.dropAbout(id), id]
  })
  if (line) tags.push([line === "subject" ? "Subject" : "Preview text", "", () => editor.select(null), line])
  return tags.length > 0 && <ul className="tags" aria-label="About">{tags.map(([label, words, drop, key]) => <li key={key}><b>{label}</b>{words && <span>{words}</span>}<button type="button" aria-label={`Remove ${label.toLowerCase()} from the message`} onClick={drop}><Cross /></button></li>)}</ul>
}

function Item({item, working, dashes}) {
  const editor = useEditor()
  if (item.who === "you") return <p className="you">{item.text}</p>
  if (item.who === "agent") return item.text ? <div className="says"><Words text={dashes ? item.text : undash(item.text)} /></div> : null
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
