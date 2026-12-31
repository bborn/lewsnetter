// Starting a brand from a website: ask, wait, then show what was found on the
// sample email. It fills in the page like typing does, so nothing is saved until
// the person presses Save.
import {useId, useState} from "react"
import {merge} from "../email_blocks/document.js"
import {FONTS, isWebFont, recolor} from "../email_blocks/brand.js"
import {kitFrom} from "../email_blocks/compile.js"

const HEX = /^#[0-9a-f]{6}$/, PICTURE = /^data:(image\/(?:png|jpeg|webp|svg\+xml));base64,([A-Za-z0-9+/=]+)$/
const wait = (ms) => new Promise((done) => setTimeout(done, ms))

// The found colors, fonts and shape as a look, with dark values to match.
export function lookFrom({colors = {}, fonts = {}, site_fonts: own = {}, radius}) {
  let look = {}
  for (const role of ["ink", "primary", "accent"]) if (HEX.test(colors[role])) look = merge(look, recolor(role, colors[role], kitFrom(look)))
  // The site's own font when it is one of ours, or the most similar.
  const known = Object.entries(fonts).map(([role, font]) => [role, isWebFont(own[role]) ? own[role] : font]).filter(([role, font]) => ["heading", "body"].includes(role) && FONTS.includes(font))
  // A page that names only one font uses it for everything.
  if (known.length) look.fonts = {heading: known[0][1], body: known[0][1], ...Object.fromEntries(known)}
  if (radius >= 0 && radius <= 40) look.button = {radius}
  return look
}

export function pictureFrom(address) {
  const [, type, data] = PICTURE.exec(address) || []
  return data && new File([Uint8Array.from(atob(data), (c) => c.charCodeAt(0))], "logo", {type})
}

async function read(website, {urls, headers}) {
  const ask = async (url, options) => {
    const reply = await fetch(url, {credentials: "same-origin", ...options, headers}).catch(() => null), answer = await reply?.json().catch(() => null)
    if (!reply?.ok || !answer || answer.error) throw new Error(answer?.error || "Something went wrong. Check your connection and try again.")
    return answer
  }
  const {url} = await ask(urls.read, {method: "POST", body: JSON.stringify({website})})
  for (let i = 0; i < 90; i++) {
    await wait(i < 10 ? 500 : 1500)
    const {status, result} = await ask(url)
    if (status === "done") return result
  }
  throw new Error("The website took too long. Try again.")
}

export function Website({urls, headers, onFound}) {
  const id = useId(), [website, setWebsite] = useState(""), [state, setState] = useState({})
  const go = async (e) => {
    e.preventDefault()
    if (!website.trim() || state.busy) return
    setState({busy: true})
    try { const found = await read(website, {urls, headers: {...headers(), "Content-Type": "application/json"}}); await onFound(found); setState({found}) } catch (error) { setState({problem: error.message}) }
  }
  const {found} = state, own = [...new Set(Object.values(found?.site_fonts || {}))].filter((font) => !isWebFont(font))
  return <form className="website" onSubmit={go}>
    <label htmlFor={id}>Import from your website</label>
    <div className="row"><input id={id} type="text" inputMode="url" autoCapitalize="none" autoCorrect="off" spellCheck={false} placeholder="example.com" value={website} onChange={(e) => setWebsite(e.target.value)} aria-describedby={`${id}-note`} />
      <button className="btn primary" disabled={!website.trim() || state.busy}>{state.busy ? "Importing" : "Import"}</button></div>
    <p id={`${id}-note`} className={state.problem ? "problem" : "note"} role="status">{state.problem || (state.busy ? "This can take 20 seconds."
      : found ? `Imported. Not saved yet.${own.length ? ` Closest fonts to ${own.join(" and ")}.` : ""}`
        : "")}</p>
  </form>
}
