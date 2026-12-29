import { Controller } from "@hotwired/stimulus"
import { forget } from "../unsaved_campaigns"

// Removes the kept copy of a campaign's unsaved text once the server says the
// campaign was saved, sent or deleted.
export default class extends Controller {
  static values = { key: String }

  connect() {
    forget(this.keyValue)
  }
}
