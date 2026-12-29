import { Controller } from "@hotwired/stimulus"

// Loads the page again every few seconds while something on it is in progress.
export default class extends Controller {
  connect() {
    this.timer = setTimeout(() => window.location.reload(), 4000)
  }

  disconnect() {
    clearTimeout(this.timer)
  }
}
