import { Controller } from "@hotwired/stimulus"

// Shows only the parts that belong to what is chosen in a select. A part says
// which with data-shown-for-value="event". What is hidden is still sent, so
// changing your mind loses nothing.
export default class extends Controller {
  static targets = ["choice", "part"]

  // Also after going back, when the browser has put another choice in.
  connect() { this.show() }

  show() {
    this.partTargets.forEach(part => { part.hidden = part.dataset.shownForValue !== this.choiceTarget.value })
  }
}
