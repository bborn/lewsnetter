// The conversation with the agent, with no React in it. What it changes in the
// email doesn't come through here: the server says there is a newer version
// (EmailChannel) and the editor works it in, the same for this agent as for one
// connected through MCP.
//
// `editor.state.agent` holds `status` (idle, working, offline), `draft` (what is
// being written), `allowance` (what is left of the AI, when there is something to
// say: `state` low or out, `message`, and `more` and `own_key`, two
// addresses that may be missing) and `items`, each with an `id` and `who`: you, agent, step,
// ask (it needs a yes) or turn (a turn that ended).
import {inOrder} from "../chat_events.js"

const SILENCE = 15000, PATIENCE = 10000

// One event from ChatChannel, applied to the conversation.
export function reduce(agent, event) {
  const {items} = agent, put = (item) => {
    const at = items.findIndex((i) => i.id === item.id && i.who === item.who)
    return {...agent, items: at < 0 ? [...items, item] : items.with(at, {...items[at], ...item})}
  }
  switch (event.type) {
    // After a restart, the half sentence and the step that never ended go.
    case "turn_start": return {...agent, status: "working", problem: null, items: event.again ? items.filter((i) => !i.busy && (i.who !== "agent" || i.whole !== false)) : items}
    case "waiting": return {...agent, problem: event.message}
    case "message_gone": return {...agent, items: items.filter((i) => i.who !== "you" || i.id !== event.message_id)}
    case "message_full":
      if (event.role === "user") return {...put({id: event.message_id, who: "you", text: event.content}), asked: null}
      return {...put({id: event.message_id, who: "agent", text: event.content}), status: "idle"}
    case "message_start": return put({id: event.message_id, who: "agent", text: "", whole: false})
    case "chunk": {
      const now = items.find((i) => i.who === "agent" && i.id === event.message_id)
      return now?.whole ? agent : put({id: event.message_id, who: "agent", text: (now?.text || "") + event.content_delta, whole: false})
    }
    case "message_end":
      if (event.aside) return {...agent, items: items.filter((i) => !(i.who === "agent" && i.id === event.message_id))}
      return event.content?.trim() ? put({id: event.message_id, who: "agent", text: event.content, whole: true}) : agent
    case "tool_call": return put({id: event.tool_call_id, who: "step", name: event.name, label: event.arguments?.label, busy: true})
    case "tool_result": {
      const at = items.findLastIndex((i) => i.who === "step" && i.busy)
      if (at < 0) return agent
      // A call that was refused is the agent's to fix, and it tries again.
      return {...agent, items: event.ok ? items.with(at, {...items[at], busy: false}) : items.toSpliced(at, 1)}
    }
    case "approval_request": return put({id: event.tool_call_id, who: "ask", text: event.summary})
    case "approval_decided": return {...agent, items: items.filter((i) => !(i.who === "ask" && i.id === event.tool_call_id))}
    case "allowance": return {...agent, allowance: event.allowance ?? null}
    case "turn_end": {
      const settled = {...agent, allowance: event.allowance ?? null, status: "idle", asked: null, problem: null, items: items.filter((i) => i.who !== "turn" || i.id !== event.turn).map((i) => i.busy ? {...i, busy: false} : i)}
      return {...settled, items: [...settled.items, {id: event.turn, who: "turn", stopped: event.stopped, limit: event.limit}]}
    }
    default: return agent
  }
}

export class Agent {
  constructor(editor, cable) {
    this.editor = editor; this.cable = cable; this.id = null; this.talk = null; this.connected = null; this.undone = []
    this.take = inOrder((event) => this.receive(event))
    editor.state.agent = {status: "idle", items: [], draft: "", asked: null, problem: null, allowance: editor.page.agent.allowance ?? null}
    if (!cable) return
    cable.subscriptions.create({channel: "EmailChannel", campaign_id: editor.page.id}, {received: (event) => editor.newer(event), connected: () => this.missed()})
    if (editor.page.agent.ready) this.load()
  }

  get state() { return this.editor.state.agent }
  // The AI is used up, for now.
  get out() { return this.state.allowance?.state === "out" }
  set(patch) { this.editor.update({agent: {...this.state, ...patch}}) }
  // What the person undid of the agent's work. It hears of it with the next
  // request, or it would talk about changes that are gone.
  tookBack(entries) { this.undone.push(...entries.filter((e) => e.by === "agent").map((e) => e.label)) }
  putBack({label}) { const at = this.undone.lastIndexOf(label); if (at >= 0) this.undone.splice(at, 1) }
  write(draft) { this.set({draft}) }

  async request(method) {
    const {urls, autosave} = this.editor
    const reply = await fetch(urls.chat, {method, credentials: "same-origin", headers: {Accept: "application/json", "X-CSRF-Token": autosave.token}})
    if (!reply.ok) throw new Error(`chat: ${reply.status}`)
    return reply.json()
  }

  // The conversation as the server has it. Asked for at the start, after the
  // connection was gone, and when a turn has been silent for a while.
  async load() {
    try {
      const {id, items, running, allowance = null} = await this.request("GET")
      const turns = this.id === id ? this.state.items.filter((i) => i.who === "turn").slice(-1) : []
      if (id) this.listen(id)
      this.set({items: running ? items : [...items, ...turns], status: running ? "working" : "idle", asked: null, allowance}); this.watch()
    } catch { if (this.state.status === "working") this.watch() }
  }
  watch() { clearTimeout(this.silence); if (this.state.status === "working") this.silence = setTimeout(() => this.load(), SILENCE) }

  // Changes made while the connection was gone.
  async missed() { if (this.once) this.editor.newer({revision: null, label: null, turn: null}); this.once = true }

  listen(id) {
    if (this.id === id) return
    this.talk?.unsubscribe(); this.id = id; let before = false
    this.connected = new Promise((resolve, reject) => {
      this.talk = this.cable.subscriptions.create({channel: "ChatChannel", chat_id: id}, {
        connected: () => { resolve(); if (before) this.load(); before = true },
        rejected: () => { this.id = null; reject(new Error("rejected")) },
        received: this.take
      })
      setTimeout(() => reject(new Error("no answer")), PATIENCE)
    })
    this.connected.catch(() => {})
  }

  receive(event) {
    if (event.type === "error") return this.fail(event.content || this.state.draft, event.message)
    const step = event.type === "tool_result" && this.state.items.findLast((i) => i.who === "step" && i.busy)
    this.editor.update({agent: reduce(this.state, event)}); this.watch()
    if (step && event.ok && step.name === "brand_update") this.editor.refreshBrand()
  }

  async send(text = this.state.draft) {
    const words = text.trim(), {editor} = this
    if (!words || this.out || this.state.status === "working") return
    this.set({status: "working", draft: text === this.state.draft ? "" : this.state.draft, asked: words, problem: null})
    // The agent works on the email as it is saved.
    if (!await editor.autosave.flush()) return this.fail(words, "Your latest changes aren’t saved, so the agent can’t see them yet. Fix that first, then send this again.")
    try {
      if (!this.id) this.listen((await this.request("POST")).id)
      await this.connected
      if (!this.talk.perform("send_message", {content: words, selected: editor.about, line: editor.state.line, undone: this.undone})) throw new Error("closed")
      this.undone = []
      this.watch()
    } catch { this.fail(words, "The agent can’t be reached. Check your connection and try again.") }
  }
  fail(draft, problem) { this.set({status: "idle", asked: null, draft, problem}) }

  stop() { this.talk?.perform("stop") }
  answer(id, yes) {
    if (this.state.status === "working") return
    this.set({status: "working", items: this.state.items.filter((i) => !(i.who === "ask" && i.id === id))})
    this.talk.perform(yes ? "approve" : "decline", {tool_call_id: id}); this.watch()
  }

  async startOver() {
    try { this.listen((await this.request("POST")).id); this.set({items: [], problem: null, asked: null}) } catch { this.set({problem: "That didn’t work. Check your connection and try again."}) }
  }
}
