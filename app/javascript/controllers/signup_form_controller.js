import { Controller } from "@hotwired/stimulus"

// The setup page of a sign-up form (account/signup_forms/edit). The server draws
// the preview from the real pages and the real email, with what is typed now.
// Nothing is saved until a button at the top is pressed.
const WIDTHS = { computer: 640, phone: 390 }

export default class extends Controller {
  static targets = ["form", "stage", "frame", "bar", "note", "checklist", "message", "url", "questions", "question", "questionTemplate", "addQuestion",
    "tags", "tag", "tagTemplate", "newTag", "codes"]
  static values = { url: String, tab: { type: String, default: "page" }, device: { type: String, default: "computer" }, maxQuestions: Number }

  connect() {
    this.showAfter()
    this.countQuestions()
    this.refresh()
    this.resized = new ResizeObserver(() => this.fit())
    this.resized.observe(this.stageTarget)
  }

  disconnect() {
    clearTimeout(this.timer)
    this.request?.abort()
    this.resized.disconnect()
  }

  changed() {
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.refresh(), 300)
  }

  async refresh() {
    this.request?.abort()
    const request = this.request = new AbortController()
    const body = new FormData(this.formTarget)
    body.delete("_method") // the form saves with PATCH, and this isn't a save
    try {
      const response = await fetch(this.urlValue, { method: "POST", body, headers: { Accept: "application/json" }, signal: request.signal })
      if (!response.ok) throw new Error(response.status)
      this.preview = await response.json()
      this.checklistTarget.innerHTML = this.preview.checklist
      this.noteTarget.textContent = "Preview"
      this.draw()
    } catch (error) {
      if (error.name !== "AbortError") this.noteTarget.textContent = "The preview didn't load"
    }
  }

  tab({ params }) { this.tabValue = params.name }

  device({ params }) { this.deviceValue = params.name }

  tabValueChanged(name) {
    this.press("tab", name)
    this.draw()
  }

  deviceValueChanged(name) {
    this.press("device", name)
    this.fit()
  }

  press(kind, name) {
    this.element.querySelectorAll(`[data-action*="signup-form#${kind}"]`).forEach(button => {
      button.setAttribute("aria-pressed", button.dataset.signupFormNameParam === name)
    })
  }

  draw() {
    const shown = this.preview?.[this.tabValue]
    if (!shown) return
    this.barTarget.textContent = shown.bar
    this.frameTarget.srcdoc = shown.html
  }

  // The frame is as wide as a real screen and shrinks to fit, so the page picks
  // the same layout as it would there.
  fit() {
    const inside = this.frameTarget.contentDocument?.documentElement
    if (!inside) return
    const width = WIDTHS[this.deviceValue]
    const scale = Math.min(1, this.stageTarget.clientWidth / width)
    Object.assign(this.frameTarget.style, { width: `${width}px`, height: "0", transform: `scale(${scale})` })
    const height = inside.scrollHeight
    this.frameTarget.style.height = `${height}px`
    this.frameTarget.style.marginLeft = `${(this.stageTarget.clientWidth - width * scale) / 2}px`
    this.stageTarget.style.height = `${height * scale}px`
  }

  showAfter() {
    const toPage = this.formTarget.elements.after.value === "url"
    this.urlTarget.hidden = !toPage
    this.messageTarget.hidden = toPage
    this.urlTarget.querySelector("input").required = toPage
  }

  addQuestion() {
    const html = this.questionTemplateTarget.innerHTML.replaceAll("[NEW]", `[${Date.now()}]`)
    this.questionsTarget.insertAdjacentHTML("beforeend", html)
    this.questionTargets.at(-1).querySelector("input[type=text]").focus()
    this.countQuestions()
  }

  removeQuestion({ target }) {
    this.questionOf(target).remove()
    this.countQuestions()
    ;(this.addQuestionTarget.hidden ? this.questionTargets.at(-1).querySelector("input[type=text]") : this.addQuestionTarget).focus()
    this.changed()
  }

  moveUp({ target }) { this.move(target, question => question.previousElementSibling?.before(question)) }

  moveDown({ target }) { this.move(target, question => question.nextElementSibling?.after(question)) }

  move(button, step) {
    step(this.questionOf(button))
    button.focus() // moving it in the page takes the focus away
    this.changed()
  }

  showChoices({ target }) {
    this.questionOf(target).querySelector("[data-choices]").hidden = !target.value.startsWith("choose_")
  }

  questionOf(element) { return element.closest("[data-signup-form-target=question]") }

  countQuestions() { this.addQuestionTarget.hidden = this.questionTargets.length >= this.maxQuestionsValue }

  // Card or Plain, for the owner's own site.
  code({ params }) {
    const codes = [...this.codesTarget.querySelectorAll("[data-code]")]
    codes.forEach(one => { one.hidden = one.dataset.code !== params.name })
    codes.find(one => !one.hidden).querySelector("[aria-pressed=true]").focus()
  }

  addTag(event) {
    event.preventDefault() // Enter in this box must not save the form
    const name = this.newTagTarget.value.trim().replace(/\s+/g, " ")
    this.newTagTarget.value = ""
    this.newTagTarget.focus()
    if (!name || this.tagTargets.some(tag => tag.querySelector("input").value === name)) return
    const tag = this.tagTemplateTarget.content.cloneNode(true)
    tag.querySelector("input").value = name
    tag.querySelector("[data-name]").textContent = name
    tag.querySelector("button").setAttribute("aria-label", `Remove the tag ${name}`)
    this.tagsTarget.append(tag)
  }

  removeTag({ target }) {
    target.closest("[data-signup-form-target=tag]").remove()
    this.newTagTarget.focus()
  }
}
