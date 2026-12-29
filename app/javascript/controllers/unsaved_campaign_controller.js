import { Controller } from "@hotwired/stimulus"
import { read, write, forget, forgetAll } from "../unsaved_campaigns"

// Keeps what someone types in the campaign form in this tab, and puts it back
// when they return to it. Nothing is sent to the server.
//
// Two things can be kept:
//   draft   the unsaved changes, with the version of the campaign it was typed on.
//   older   a draft whose campaign was saved somewhere else since. It is
//           offered in a notice and never put over the saved version by itself.
//
// UnsavedCampaignHelper#unsaved_campaign_data has the values, and
// ForgetUnsavedCampaignController removes the copy after a save or delete, or once it goes out.
export default class extends Controller {
  static targets = ["draftNotice", "olderNotice"]
  static values = {
    key: String,
    user: String,
    version: String,
    // The server sent the form back with errors, so it holds unsaved text.
    failed: Boolean,
    // The body is last: writing it refreshes the preview, which reads the rest.
    fields: { type: Array, default: ["subject", "preheader", "body_mjml", "delivery_format", "segment_id", "sender_address_id", "scheduled_for", "body_markdown"] }
  }

  connect() {
    forgetAll({ except: this.userValue })

    let { draft, older } = read(this.keyValue)
    this.version = this.versionValue
    this.returned = false
    // Fields to keep even if nobody touches them on this page.
    this.unsavedNames = []

    if (this.failedValue) {
      this.version = draft?.version || this.version
      this.unsavedNames = Object.keys(draft?.values || this.current)
      draft = this.typed
    } else if (draft && this.isSaved(draft.values)) {
      draft = null
    } else if (draft && draft.version !== this.version) {
      older = draft
      draft = null
    }
    if (older && this.isSaved(older.values)) older = null

    this.returned = !!draft && !this.failedValue
    this.store(draft, older)
    // A reload can leave old text in the fields, so write the saved values too.
    if (this.returned || (older && !this.failedValue)) this.fill({ ...this.saved, ...draft?.values })
  }

  // Runs on every change to the form.
  keep() {
    this.store(this.typed, this.older)
  }

  discard() {
    this.fill(this.saved)
    this.keep()
    this.focusSubject()
  }

  useOlder() {
    const { values } = this.older
    this.older = null
    this.returned = true
    this.fill(values)
    this.keep()
    this.focusSubject()
  }

  discardOlder() {
    this.store(this.draft, null)
    this.focusSubject()
  }

  store(draft, older) {
    this.draft = draft
    this.older = older
    if (draft || older) write(this.keyValue, { draft, older })
    else forget(this.keyValue)
    this.draftNoticeTarget.hidden = !(draft && this.returned)
    this.olderNoticeTarget.hidden = !older
  }

  // The changed fields only. The others keep following the saved campaign.
  get typed() {
    const { current, saved } = this
    const values = Object.fromEntries(Object.entries(current)
      .filter(([name, value]) => value !== saved[name] || this.unsavedNames.includes(name)))
    return Object.keys(values).length ? { version: this.version, values } : null
  }

  // Values only, never HTML.
  fill(values) {
    this.eachField((field, name) => {
      const value = values[name]
      if (typeof value !== "string") return
      // A segment, sender or template can be gone by now.
      if (field.options && ![...field.options].some(option => option.value === value)) return
      field.value = value
      this.application.getControllerForElementAndIdentifier(field, "markdown-editor")?.setValue(value)
    })
  }

  // The button that was pressed is gone.
  focusSubject() {
    this.field("subject").focus({ preventScroll: true })
  }

  isSaved(values) {
    const saved = this.saved
    return Object.entries(values).every(([name, value]) => value === saved[name])
  }

  get current() {
    return this.valuesBy(field => field.value)
  }

  // What the server put in the form, whatever is in the fields now.
  get saved() {
    return this.valuesBy(field => {
      if (!field.options) return field.defaultValue
      return ([...field.options].find(option => option.defaultSelected) || field.options[0]).value
    })
  }

  valuesBy(value) {
    const values = {}
    this.eachField((field, name) => { values[name] = value(field).replace(/\r\n?/g, "\n") })
    return values
  }

  eachField(callback) {
    this.fieldsValue.forEach(name => {
      const field = this.field(name)
      if (field) callback(field, name)
    })
  }

  field(name) {
    return this.element.elements[`campaign[${name}]`]
  }
}
