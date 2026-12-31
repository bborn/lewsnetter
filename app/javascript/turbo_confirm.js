// Beautiful Turbo confirm dialogs.
//
// Replaces window.confirm() (the ugly browser-native dialog) with our own
// styled <dialog id="turbo-confirm"> element. Every link / button with
// `data-turbo-confirm="…"` flows through this on click. The destructive
// styling kicks in automatically when the triggering element looks like a
// delete (data-turbo-method="delete" or method=delete form, OR the
// rendered text matches /delete|remove|destroy/i).
//
// Pattern from https://boringrails.com/articles/data-turbo-confirm-beautiful-dialog/

import { Turbo } from "@hotwired/turbo-rails"

const DIALOG_ID = "turbo-confirm"
const DESTRUCTIVE_TEXT = /\b(delete|destroy|remove|unsubscribe|purge|cancel\s+account|sign\s+out|logout)\b/i

// A form with several buttons goes by the one that was pressed: "Close form" is
// no delete because a "Remove" button sits next to it.
function isDestructive(element, submitter) {
  if (!element) return false
  const m = element.dataset?.turboMethod || element.getAttribute?.("method") || ""
  if (m.toLowerCase() === "delete") return true
  // Forms with method=post but a hidden _method=delete (Rails button_to)
  const hidden = element.querySelector?.('input[name="_method"][value="delete"]')
  if (hidden) return true
  const pressed = submitter || element
  const label = (pressed.innerText || pressed.value || "").trim()
  return DESTRUCTIVE_TEXT.test(label)
}

// Turbo submits a link with data-turbo-method through a hidden form that knows
// nothing of the link, so remember which one was clicked.
let clickedLink = null
document.addEventListener("click", (event) => {
  clickedLink = event.target.closest?.("a[data-turbo-confirm]") || null
}, true)

// The yes repeats the action that was pressed: "Close form", "Remove key". A
// button can have another one: data-confirm-label="Turn it off".
function yes(pressed) {
  if (!pressed) return ""
  if (pressed.dataset?.confirmLabel) return pressed.dataset.confirmLabel
  if (pressed.tagName === "FORM") return ""
  return (pressed.innerText || pressed.value || "").replace(/\s+/g, " ").trim()
}

Turbo.setConfirmMethod((message, element, submitter) => {
  const dialog = document.getElementById(DIALOG_ID)
  if (!dialog) {
    // Fallback to native confirm if the dialog isn't on the page.
    return Promise.resolve(window.confirm(message))
  }

  const destructive = isDestructive(element, submitter)
  const pressed = submitter || clickedLink || element
  clickedLink = null
  dialog.classList.toggle("is-destructive", destructive)
  dialog.querySelector("[data-eyebrow]").textContent = destructive ? "Confirm" : "Confirm"
  dialog.querySelector("[data-message]").textContent = message
  const confirmBtn = dialog.querySelector("[data-confirm]")
  confirmBtn.textContent = yes(pressed) || (destructive ? "Delete" : "Continue")

  dialog.returnValue = ""
  dialog.showModal()
  // Move focus to Cancel so a stray Enter doesn't auto-confirm.
  dialog.querySelector("[data-cancel]")?.focus()

  return new Promise((resolve) => {
    dialog.addEventListener("close", () => {
      resolve(dialog.returnValue === "confirm")
    }, { once: true })
  })
})

// Close on backdrop click.
document.addEventListener("click", (event) => {
  const dialog = document.getElementById(DIALOG_ID)
  if (!dialog || !dialog.open) return
  // event.target is the dialog itself when the user clicks the backdrop
  // (because <form method=dialog> children stop propagation).
  if (event.target === dialog) {
    dialog.returnValue = "cancel"
    dialog.close()
  }
})
