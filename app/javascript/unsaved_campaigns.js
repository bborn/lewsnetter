// Text someone typed in the campaign editor and hasn't saved, kept in this
// tab's sessionStorage. Keys are "unsaved-campaign:<user>:<team>:<campaign>".
//
// Storage can be full or blocked. Then nothing is kept, and the editor works
// without it.
const PREFIX = "unsaved-campaign:"

export function read(key) {
  try {
    return JSON.parse(sessionStorage.getItem(PREFIX + key)) || {}
  } catch (_e) {
    return {}
  }
}

export function write(key, entry) {
  try {
    sessionStorage.setItem(PREFIX + key, JSON.stringify(entry))
  } catch (_e) {
    // Text from a moment ago would come back as if it were the latest.
    forget(key)
  }
}

export function forget(key) {
  try {
    sessionStorage.removeItem(PREFIX + key)
  } catch (_e) { /* storage is blocked, so there is nothing to remove */ }
}

// Forgets every campaign, or every one that isn't this user's.
export function forgetAll({ except } = {}) {
  try {
    Object.keys(sessionStorage)
      .filter(key => key.startsWith(PREFIX) && !(except && key.startsWith(`${PREFIX}${except}:`)))
      .forEach(key => sessionStorage.removeItem(key))
  } catch (_e) { /* storage is blocked, so there is nothing to remove */ }
}

// Signing out is a form in the menu and a Turbo link in onboarding. Both submit.
document.addEventListener("submit", event => {
  if (new URL(event.target.action, location.href).pathname.endsWith("/sign_out")) forgetAll()
}, true)
