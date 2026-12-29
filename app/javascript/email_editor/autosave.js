// Sends the email to the server a moment after each change, one request at a
// time. Knows nothing about the editor: it is handed the content and says how
// saving is going. `status` is saved, saving, refused, conflict, locked,
// offline or signed-out.
const QUIET = 800, LONGEST = 5000, RETRY = [2000, 5000, 10000, 30000]

export class Autosave {
  constructor({url, token, revision, content, onStatus, onReply, fetch: send = (...a) => fetch(...a), reloadToken}) {
    Object.assign(this, {url, token, revision, content, onStatus, onReply, send, reloadToken})
    this.status = "saved"; this.dirty = false; this.busy = null; this.since = 0; this.failures = 0
  }

  // The work in the page that the server does not have yet.
  get pending() { return this.dirty || !!this.busy }

  change() {
    this.dirty = true; this.since ||= Date.now()
    if (this.status === "conflict" || this.status === "locked") return
    if (["saved", "refused"].includes(this.status)) this.say("saving")
    this.later(Math.max(0, Math.min(QUIET, this.since + LONGEST - Date.now())))
  }

  later(ms) { clearTimeout(this.timer); this.timer = setTimeout(() => this.flush(), ms) }
  say(status, detail = {}) { this.status = status; this.onStatus(status, detail) }

  // Saves now. True when the server has everything.
  async flush() {
    clearTimeout(this.timer)
    if (this.busy) await this.busy
    if (!this.dirty) return this.status === "saved"
    if (this.status === "conflict" || this.status === "locked") return false
    this.busy = this.save()
    try { await this.busy } finally { this.busy = null }
    if (this.dirty && this.status === "saving") return this.flush()
    return !this.dirty && this.status === "saved"
  }

  async save(retried = false) {
    this.dirty = false; this.since = 0
    let reply, body
    try {
      reply = await this.send(this.url, {
        method: "PATCH", credentials: "same-origin",
        headers: {"Content-Type": "application/json", Accept: "application/json", "X-CSRF-Token": this.token},
        body: JSON.stringify({revision: this.revision, ...this.content()})
      })
      body = await reply.json().catch(() => null)
      if (body) this.onReply?.(body)
    } catch { return this.again("offline") }

    if (reply.ok && body?.revision) {
      this.revision = body.revision; this.failures = 0
      return this.say(this.dirty ? "saving" : "saved")
    }
    if (reply.status === 409 && body) {
      this.dirty = true
      return body.editable ? this.say("conflict", {email: body.email, by: body.by}) : this.say("locked")
    }
    if (reply.status === 422 && body?.errors) { this.dirty = true; return body.locked ? this.say("locked") : this.say("refused", {errors: body.errors}) }
    // Signing in again gives the page's token a new value.
    if (!retried && this.reloadToken && [401, 403, 422].includes(reply.status)) {
      const token = await this.reloadToken().catch(() => null)
      if (token) { this.token = token; return this.save(true) }
    }
    this.again(reply.status === 401 || reply.redirected ? "signed-out" : "offline")
  }

  again(status) {
    this.dirty = true; this.say(status)
    this.later(RETRY[Math.min(this.failures++, RETRY.length - 1)])
  }

  // After a conflict: carry on from the server's version, with whatever the
  // page holds now.
  resolve(revision) { this.revision = revision; this.status = "saving"; this.change(); return this.flush() }
}
