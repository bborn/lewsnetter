import { Controller } from "@hotwired/stimulus"

// Focuses a field when the page opens, and scrolls only as far as it takes to
// show the field. The browser's own autofocus centers it. A bar over the bottom
// of the page is allowed for with scroll-padding-bottom in the CSS.
//
// Usage: <input data-controller="focus-in-view">
export default class extends Controller {
  connect() {
    // Turbo scrolls to the top after this, so wait for the next frame.
    this.frame = requestAnimationFrame(() => {
      this.element.focus({ preventScroll: true })
      // Going back or reloading returns people to where they were.
      if (window.scrollY === 0) this.element.scrollIntoView({ block: "nearest" })
    })
  }

  disconnect() {
    cancelAnimationFrame(this.frame)
  }
}
