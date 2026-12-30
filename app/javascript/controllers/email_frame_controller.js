import { Controller } from "@hotwired/stimulus"

// Shows an email at the size of its box: the frame is as wide as an email on a
// computer (or `width`), and made smaller to fit. With `whole`, the box grows to
// the length of the email.
export default class extends Controller {
  static values = { width: { type: Number, default: 640 }, whole: Boolean }

  connect() {
    this.frame = this.element.querySelector("iframe")
    this.fit = this.fit.bind(this)
    this.frame.addEventListener("load", this.fit)
    this.watcher = new ResizeObserver(this.fit)
    this.watcher.observe(this.element)
  }

  disconnect() {
    this.watcher.disconnect()
    this.frame.removeEventListener("load", this.fit)
  }

  fit() {
    const scale = Math.min(1, this.element.clientWidth / this.widthValue)
    this.frame.style.width = `${this.element.clientWidth / scale}px`
    // Not a transform, which leaves faint lines between bands of one color.
    this.frame.style.zoom = scale
    const length = this.wholeValue && this.frame.contentDocument?.body?.scrollHeight
    if (length) this.element.style.height = `${Math.ceil(length * scale)}px`
    this.frame.style.height = `${this.element.clientHeight / scale}px`
  }
}
