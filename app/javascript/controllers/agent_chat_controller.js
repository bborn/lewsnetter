import { Controller } from "@hotwired/stimulus"
import { createConsumer } from "@rails/actioncable"
import { inOrder } from "../chat_events.js"
import { escapeHtml } from "../html_escape"

// Wires the agent chat panel (right-side floating + dedicated show page).
// Subscribes to ChatChannel for the given chat_id; submit perform sends a
// `send_message` action; received events render styled bubbles via the
// server-rendered HTML in the payload.
export default class extends Controller {
  static targets = ["messages", "input", "panel", "send", "allowance"]
  static values = { chatId: Number }

  connect() {
    if (!this.hasChatIdValue || !this.chatIdValue) {
      console.debug("[agent-chat] no chat id; subscription skipped")
      return
    }
    this.consumer = createConsumer()
    this.subscription = this.consumer.subscriptions.create(
      { channel: "ChatChannel", chat_id: this.chatIdValue },
      {
        received: inOrder((event) => this.handleEvent(event)),
        connected: () => console.debug("[agent-chat] connected"),
        rejected: () => console.warn("[agent-chat] subscription rejected — auth?")
      }
    )
  }

  disconnect() {
    this.subscription?.unsubscribe()
    this.consumer?.disconnect()
  }

  toggle() {
    if (this.hasPanelTarget) this.panelTarget.toggleAttribute("hidden")
  }

  // What is left of the AI (account/chats/_allowance). At nothing the box is off.
  allowanceTargetConnected() { this.applyAllowance() }

  applyAllowance() {
    const out = this.allowanceTarget.querySelector("[data-ai-out]") !== null
    if (this.hasInputTarget) this.inputTarget.disabled = out
    if (this.hasSendTarget) this.sendTarget.disabled = out
  }

  submit(e) {
    e.preventDefault()
    const text = this.inputTarget.value.trim()
    if (!text || !this.subscription) return
    this.subscription.perform("send_message", { content: text })
    this.inputTarget.value = ""
  }

  // Approve / Decline on a pending tool call card (account/chats/_approval).
  // The buttons go at once so a second click sends nothing; the server
  // ignores a decision on a call that is already answered anyway.
  approve(e) {
    this.decide("approve", e)
  }

  decline(e) {
    this.decide("decline", e)
  }

  decide(action, e) {
    const toolCallId = e.params.toolCallId
    if (!toolCallId || !this.subscription) return
    e.currentTarget.closest("[data-approval-actions]")?.querySelectorAll("button").forEach(b => { b.disabled = true })
    this.subscription.perform(action, { tool_call_id: String(toolCallId) })
  }

  // ⌘+Enter (mac) / Ctrl+Enter (everyone else) submits. Plain Enter inserts
  // a newline so multi-line prompts still work. Wired via:
  //   data-action="keydown->agent-chat#keydown"
  // on the textarea.
  keydown(e) {
    if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) {
      this.submit(e)
    }
  }

  // Event types from ChatChannel:
  //   message_full    {message_id, role, html}                    — render whole bubble (user msg, errors, no-LLM fallback)
  //   message_gone    {message_id}                                — take it away again, it couldn't be passed on
  //   again                                                       — the reply was cut off and goes on: drop the half sentence
  //   message_start   {message_id, role}                          — open a streaming bubble for chunks
  //   chunk           {message_id, content_delta}                 — append text to the streaming bubble
  //   message_end     {message_id, html}                          — replace bubble with final markdown-rendered HTML
  //   tool_call       {tool_call_id, name, arguments}             — "→ Calling foo({…})"
  //   tool_result     {result_excerpt}                            — "← result"
  //   approval_request {tool_call_id, html}                       — Approve/Decline card for a paused call
  //   approval_decided {tool_call_id, approved}                   — swap the card's buttons for the decision
  //   notice          {html}                                      — why the turn stopped
  //   allowance       {html}                                      — the line about how much AI is left
  handleEvent(event) {
    if (!this.hasMessagesTarget) return

    switch (event.type) {
      case "message_full":
        this.appendHtml(event.html, event.message_id)
        break
      case "message_gone":
        this.messagesTarget.querySelector(`[data-message="${event.message_id}"]`)?.remove()
        break
      case "again":
        this.finalizeBubble()
        break
      case "notice":
        this.appendHtml(event.html)
        break
      case "message_start":
        this.openStreamingBubble(event.message_id)
        break
      case "chunk":
        this.appendChunk(event.message_id, event.content_delta)
        break
      case "message_end":
        this.finalizeBubble(event.message_id, event.html)
        break
      case "tool_call":
        this.appendHtml(this.toolCallHtml(event.name, event.arguments))
        break
      case "tool_result":
        this.appendHtml(this.toolResultHtml(event.result_excerpt))
        break
      case "approval_request":
        this.showApproval(event.tool_call_id, event.html)
        break
      case "approval_decided":
        this.markDecided(event.tool_call_id, event.approved)
        break
      case "allowance":
        if (!this.hasAllowanceTarget) break
        this.allowanceTarget.innerHTML = event.html
        this.applyAllowance()
        break
      case "error":
        this.appendHtml(event.html || `<div class="text-rose-700 text-sm">error</div>`)
        if (event.content && this.hasInputTarget && !this.inputTarget.value) this.inputTarget.value = event.content
        break
      default:
        // Unknown event — render as a small debug line so we don't silently
        // drop something the server is sending.
        this.appendHtml(`<div class="text-xs text-zinc-500 px-2">[${event.type}]</div>`)
    }
    this.scrollToBottom()
  }

  appendHtml(html, messageId) {
    const wrapper = document.createElement("div")
    if (messageId) wrapper.dataset.message = messageId
    wrapper.innerHTML = html
    this.messagesTarget.appendChild(wrapper)
  }

  // Stream tracking: only one bubble is "currently streaming" at a time.
  // The server's message_id might shift between message_start and message_end
  // (because the persisted assistant message gets its id assigned after the
  // streaming completes), so we track by a single reference, not by id.
  openStreamingBubble() {
    if (this.streamingBubble) return
    const wrapper = document.createElement("div")
    wrapper.className = "flex justify-start"
    wrapper.innerHTML = `<div data-stream-content class="bg-white border border-zinc-200 text-zinc-900 rounded-lg px-4 py-2 max-w-[85%] text-sm whitespace-pre-wrap"></div>`
    this.messagesTarget.appendChild(wrapper)
    this.streamingBubble = wrapper
    this.streamingContent = ""
  }

  appendChunk(_messageId, delta) {
    if (!this.streamingBubble) this.openStreamingBubble()
    if (!this.streamingBubble) return
    this.streamingContent = (this.streamingContent || "") + (delta || "")
    const target = this.streamingBubble.querySelector("[data-stream-content]")
    if (target) target.textContent = this.streamingContent
  }

  finalizeBubble(_messageId, html) {
    this.streamingBubble?.remove()
    this.streamingBubble = null
    this.streamingContent = ""
    if (html) this.appendHtml(html)
  }

  // A turn that pauses on several calls sends every card still pending, so
  // replace a card already on the page instead of adding it twice.
  showApproval(toolCallId, html) {
    const existing = this.approvalCard(toolCallId)
    if (existing) {
      existing.outerHTML = html
    } else {
      this.appendHtml(html)
    }
  }

  markDecided(toolCallId, approved) {
    const actions = this.approvalCard(toolCallId)?.querySelector("[data-approval-actions]")
    if (!actions) return
    const label = approved ? "Approved" : "Declined"
    const color = approved ? "text-emerald-700 border-emerald-600 bg-emerald-50" : "text-zinc-600 border-zinc-300 bg-white"
    actions.outerHTML = `<div class="inline-block text-[11px] uppercase tracking-wider font-mono border rounded px-1.5 py-0.5 ${color}">${label}</div>`
  }

  approvalCard(toolCallId) {
    return Array.from(this.messagesTarget.querySelectorAll("[data-approval-id]"))
      .find(node => node.dataset.approvalId === String(toolCallId))
  }

  // Pretty tool call line. Argument hash gets compact JSON; long lists truncated.
  toolCallHtml(name, args) {
    const argsStr = (args && Object.keys(args).length) ? this.escapeHtml(JSON.stringify(args)) : ""
    return `<div class="flex items-center gap-2 text-xs text-zinc-500 font-mono px-2 py-1">
      <span class="text-orange-500">→</span>
      <span class="text-zinc-700">${this.escapeHtml(name)}</span><span>(${argsStr})</span>
    </div>`
  }

  toolResultHtml(excerpt) {
    return `<div class="flex items-start gap-2 text-xs text-zinc-500 font-mono px-2 py-1">
      <span class="text-emerald-500">←</span>
      <span class="break-all">${this.escapeHtml(excerpt || "")}</span>
    </div>`
  }

  escapeHtml(s) {
    return escapeHtml(s)
  }

  scrollToBottom() {
    this.messagesTarget.scrollTop = this.messagesTarget.scrollHeight
  }
}
