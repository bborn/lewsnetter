import { Controller } from "@hotwired/stimulus"
import { forget } from "../unsaved_campaigns"

// Removes the kept copy of a campaign's unsaved text once the server says the
// campaign was saved or deleted, or is going out.
export default class extends Controller {
  static values = { key: String }

  connect() {
    forget(this.keyValue)
  }
}
