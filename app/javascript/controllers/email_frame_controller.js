import { Controller } from "@hotwired/stimulus"

// Shows an email at the size of its box: the frame is as wide as an email on a
// computer, and made smaller to fit.
export default class extends Controller {
  static values = { width: { type: Number, default: 640 } }

  connect() {
    this.watcher = new ResizeObserver(() => this.fit())
    this.watcher.observe(this.element)
  }

  disconnect() {
    this.watcher.disconnect()
  }

  fit() {
    const frame = this.element.querySelector("iframe")
    const scale = this.element.clientWidth / this.widthValue
    frame.style.width = `${this.widthValue}px`
    frame.style.height = `${this.element.clientHeight / scale}px`
    frame.style.transform = `scale(${scale})`
  }
}
