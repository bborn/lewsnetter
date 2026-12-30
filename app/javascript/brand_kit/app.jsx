// The brand kit page: settings on the left, a real email on the right in light
// and in dark. Nothing changes for anyone until Save, because it restyles every
// email that hasn't gone out.
import {useEffect, useId, useMemo, useRef, useState} from "react"
import {kitFrom, toHtml} from "../email_blocks/compile.js"
import {merge} from "../email_blocks/document.js"
import {check} from "../email_blocks/checks.js"
import {COLOR_ROLES, HEADING_WEIGHTS, fontStack, recolor, roleHex} from "../email_blocks/brand.js"
import {Dialog, Seg} from "../email_editor/parts.jsx"
import {DraftInput, NumberField} from "../email_editor/fields.jsx"
import {FontNote, FontOptions, HERE, MailApp} from "../email_editor/fonts.jsx"
import {prepareLogo, whiteLogo} from "./logo.js"
import {SAMPLE} from "./sample.js"
import {Website, lookFrom, pictureFrom} from "./website.jsx"

const MAIN = ["primary", "accent", "ink"], SMALL = "(max-width: 859px)"
const HELP = {primary: "Buttons and links", accent: "One thing to notice", ink: "Words"}
const FIELDS = ["name", "logo_url", "logo_dark_url", "logo_width", "logo_tone", "look"]
const fields = (kit) => Object.fromEntries(FIELDS.map((k) => [k, kit[k] ?? (k === "look" ? {} : null)]))
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)
const token = () => document.querySelector("meta[name=csrf-token]")?.content || ""
const headers = () => ({Accept: "application/json", "X-CSRF-Token": token()})
const DOWN = "That didn’t work. Check your connection and try again."

// The saved fields, as the compiler takes them.
export const brandOf = ({name, logo_url, logo_dark_url, logo_width, logo_tone, look}, {teamName, address}) =>
  kitFrom({...look, name: name || teamName, address, ...(logo_url && {logo: {src: logo_url, dark: logo_dark_url || undefined, width: logo_width || undefined, tone: logo_tone}})})

export function BrandKit({page, mjml}) {
  const [saved, setSaved] = useState(page.kit), [draft, setDraft] = useState(() => fields(page.kit))
  const [state, setState] = useState({}), [conflict, setConflict] = useState(null), [similar, setSimilar] = useState(false)
  const small = useMedia(SMALL), brand = useMemo(() => brandOf(draft, page), [draft, page]), changed = !same(draft, fields(saved))
  const put = (patch) => { setState({}); setDraft((d) => ({...d, ...patch})) }
  const setLook = (patch) => { setState({}); setDraft((d) => ({...d, look: merge(d.look, patch)})) }

  useEffect(() => {
    if (!changed) return
    const stay = (e) => e.preventDefault()
    addEventListener("beforeunload", stay)
    return () => removeEventListener("beforeunload", stay)
  }, [changed])

  // Every logo the website has, ready to pick from. The first one that opens is used.
  const [logos, setLogos] = useState([]), [taking, setTaking] = useState(null), [problem, setProblem] = useState(null)
  const takeLogo = async (address) => {
    setTaking(address); setProblem(null)
    try { put(await uploadLogo(pictureFrom(address), brand, page)); return true } catch (e) { setProblem(e.message); return false } finally { setTaking(null) }
  }
  const found = async (result) => {
    const pictures = (result.logos || []).filter(pictureFrom)
    put({name: result.name || null, look: lookFrom(result)}); setLogos(pictures)
    for (const picture of pictures) if (await takeLogo(picture)) return
  }

  const save = async (version = saved.lock_version) => {
    setState({busy: true})
    const reply = await fetch(page.urls.save, {method: "PATCH", credentials: "same-origin", headers: {...headers(), "Content-Type": "application/json"}, body: JSON.stringify({...draft, lock_version: version})}).catch(() => null)
    const answer = await reply?.json().catch(() => null)
    if (reply?.status === 409 && answer?.kit) { setState({}); return setConflict(answer.kit) }
    if (!reply?.ok || !answer?.kit) return setState({problem: answer?.errors?.join(". ") || (reply?.status === 406 || reply?.redirected ? "You’ve been signed out. Sign in in another tab, then save again." : DOWN)})
    setSaved(answer.kit); setDraft(fields(answer.kit)); setConflict(null); setState({done: true})
  }

  return <div className="brand-page">
    <header className="top">
      <div className="top-l"><a className="link" href={page.urls.back}>{small ? "Back" : "Campaigns"}</a><h1 className="subject">Your brand</h1>
        <span className="save mono" data-save="saved" role="status">{state.busy ? "Saving" : state.done && !changed ? "Saved" : changed ? "Not saved yet" : ""}</span></div>
      <div className="top-r">
        {changed && <button type="button" className="btn ghost" onClick={() => { setDraft(fields(saved)); setState({}) }}>Undo changes</button>}
        <button type="button" className="btn primary" disabled={!changed || state.busy} onClick={() => save()}>Save</button></div>
    </header>
    <aside className="left" aria-label="Settings"><div className="panel">
      {state.problem && <p className="problem" role="alert">{state.problem}</p>}
      <p className="note">Every email you make starts with this look. {page.scheduled > 0 ? `Saving also changes ${page.scheduled === 1 ? "the email" : `the ${page.scheduled} emails`} you have scheduled.` : "Sent emails don’t change."} An email with a look of its own keeps it.</p>
      <Website urls={page.urls} headers={headers} onFound={found} />
      <h2>Name and logo</h2>
      <Name value={draft.name} teamName={page.teamName} onType={(name) => put({name})} />
      <Logo draft={draft} brand={brand} page={page} put={put} />
      {logos.length > 1 && <div className="field"><span id="site-logos">Pictures from your website</span>
        <div className="site-logos" role="group" aria-labelledby="site-logos">{logos.map((address, i) => <button key={address} type="button" disabled={!!taking} aria-label={`Use picture ${i + 1} as your logo`} onClick={() => takeLogo(address)}><img src={address} alt="" /></button>)}</div>
        {problem && <p className="problem" role="alert">{problem}</p>}</div>}
      <Colors brand={brand} look={draft.look} setLook={setLook} />
      <h2>Type</h2>
      <Font role="heading" label="Heading font" brand={brand} setLook={setLook} /><Font role="body" label="Body font" brand={brand} setLook={setLook} />
      <FontNote fonts={brand.fonts} similar={similar} onPick={setSimilar} />
      <div className="field"><Seg wide label="Heading weight" value={brand.headingWeight} options={HEADING_WEIGHTS.map(([w, name]) => [w, `${name} headings`])} onPick={(headingWeight) => setLook({headingWeight})} /></div>
      {[["h1", "Large heading", 20, 72], ["body", "Body text", 13, 22]].map(([k, label, min, max]) => <NumberField key={k} field={{label, min, max, unit: "px"}} value={brand.sizes[k]} onSet={(v) => setLook({sizes: {[k]: v}})} />)}
      <h2>Buttons</h2>
      <div className="field"><Seg wide label="Button shape" value={brand.button.radius} options={[[0, "Square"], [6, "Rounded"], [40, "Pill"]]} onPick={(radius) => setLook({button: {radius}})} /></div>
      <h2>Footer address</h2><p className="note">{page.address || "None saved yet. The law asks for one in every marketing email."} <a href={page.urls.address} target="_blank" rel="noreferrer">{page.address ? "Change it" : "Add yours"}</a></p>
      {Object.keys(draft.look).length > 0 && <button type="button" className="btn tiny pad" onClick={() => put({look: {}})}>Start over from the plain look</button>}
    </div></aside>
    <Preview brand={brand} mjml={mjml} small={small} similar={similar} setSimilar={setSimilar} />
    {conflict && <Dialog label="Someone else changed your brand">
      <h2>Someone saved your brand since you opened it</h2><p>Your changes aren’t saved yet. Load theirs, or keep yours, which replaces theirs.</p>
      <div className="row end"><button type="button" className="btn" disabled={state.busy} onClick={() => save(conflict.lock_version)}>Keep mine</button>
        <button type="button" className="btn primary" onClick={() => { setSaved(conflict); setDraft(fields(conflict)); setConflict(null) }}>Load theirs</button></div></Dialog>}
  </div>
}

function useMedia(query) {
  const [on, setOn] = useState(() => matchMedia(query).matches)
  useEffect(() => { const m = matchMedia(query), follow = () => setOn(m.matches); m.addEventListener("change", follow); return () => m.removeEventListener("change", follow) }, [query])
  return on
}

function useWidth() {
  const ref = useRef(null), [width, setWidth] = useState(1100)
  useEffect(() => { const watch = new ResizeObserver(([entry]) => setWidth(entry.contentRect.width)); watch.observe(ref.current); return () => watch.disconnect() }, [])
  return [ref, width]
}

/* ---------- Settings ---------- */

function Name({value, teamName, onType}) {
  const id = useId()
  return <div className="field"><span><label htmlFor={id}>Name</label></span><input id={id} type="text" maxLength={100} placeholder={teamName} value={value || ""} onChange={(e) => onType(e.target.value)} />
    <small>Shows when there is no logo, or pictures are off.</small></div>
}

async function upload(file, page) {
  if (file.size > page.maxImageBytes) throw new Error("That picture is too large.")
  const body = new FormData(); body.append("file", file)
  const reply = await fetch(page.urls.upload, {method: "POST", body, credentials: "same-origin", headers: headers()}).catch(() => null)
  const answer = await reply?.json().catch(() => null)
  if (!reply?.ok || !answer?.url) throw new Error(answer?.error || DOWN)
  return answer.url
}

// Logos uploaded from this tab, by address. Making a white one needs the file.
const originals = new Map()
async function uploadLogo(picked, brand, page) {
  const {file, tone, width} = await prepareLogo(picked, brand), logo_url = await upload(file, page)
  originals.set(logo_url, file)
  return {logo_url, logo_tone: tone, logo_width: width, logo_dark_url: null}
}

function Logo({draft, brand, page, put}) {
  const [busy, setBusy] = useState(null), [problem, setProblem] = useState(null), {logo_url, logo_dark_url, logo_tone} = draft
  const run = (what, work) => async (file) => { setBusy(what); setProblem(null); try { await work(file) } catch (e) { setProblem(e.message) } finally { setBusy(null) } }
  const main = run("main", async (picked) => put(await uploadLogo(picked, brand, page)))
  const dark = run("dark", async (picked) => put({logo_dark_url: await upload((await prepareLogo(picked, brand)).file, page)}))
  const white = run("dark", async () => put({logo_dark_url: await upload(await whiteLogo(originals.get(logo_url)), page)}))
  return <>
    <LogoSlot label="Logo" src={logo_url} busy={busy === "main"} onFile={main} onRemove={() => put({logo_url: null, logo_dark_url: null, logo_tone: null, logo_width: null})} />
    {logo_url && <>
      <LogoSlot label="Logo for dark backgrounds" dark src={logo_dark_url} busy={busy === "dark"} onFile={dark} onRemove={() => put({logo_dark_url: null})}>
        {!logo_dark_url && originals.has(logo_url) && logo_tone === "dark" && <button type="button" className="btn tiny" disabled={!!busy} onClick={white}>Make a white one</button>}
      </LogoSlot>
      {logo_tone === "dark" && !logo_dark_url && <p className="note">Your logo is dark, so it is hard to see for people who read in dark mode.</p>}
      <NumberField field={{label: "Logo width", min: 40, max: 400, unit: "px"}} value={brand.logo.width || 160} onSet={(logo_width) => put({logo_width})} /></>}
    {problem && <p className="problem" role="alert">{problem}</p>}
  </>
}

function LogoSlot({label, src, dark, busy, onFile, onRemove, children}) {
  const picker = useRef(null), id = useId(), [over, setOver] = useState(false)
  const take = (file) => { if (file) onFile(file) }
  return <div className="field"><span id={id}>{label}</span>
    <div className={`drop-zone logo-slot${over ? " over" : ""}`} onDragOver={(e) => { e.preventDefault(); setOver(true) }} onDragLeave={() => setOver(false)} onDrop={(e) => { e.preventDefault(); setOver(false); take(e.dataTransfer.files[0]) }}>
      {src && <span className={dark ? "logo-shown dark" : "logo-shown"}><img src={src} alt="" /></span>}
      <button type="button" className="btn tiny" disabled={busy} aria-describedby={id} onClick={() => picker.current.click()}>{busy ? "Uploading" : src ? "Replace" : "Upload"}</button>
      {children}
      {src ? <button type="button" className="link quiet" aria-label={`Remove ${label.toLowerCase()}`} onClick={onRemove}>Remove</button> : !children && <span>or drop one here</span>}
      <input ref={picker} type="file" accept="image/*,.svg" hidden aria-label={`Upload ${label.toLowerCase()}`} onChange={(e) => { take(e.target.files[0]); e.target.value = "" }} />
    </div></div>
}

function Colors({brand, look, setLook}) {
  const [more, setMore] = useState(() => Object.keys(look.colors || {}).some((role) => !MAIN.includes(role)))
  const roles = COLOR_ROLES.filter(([role]) => more || MAIN.includes(role))
  return <><h2>Colors</h2><div className="colors">{roles.map(([role, label]) => <Color key={role} role={role} label={label} brand={brand} onSet={(hex) => setLook(recolor(role, hex, brand))} />)}</div>
    {!more && <button type="button" className="link quiet" onClick={() => setMore(true)}>More colors</button>}</>
}
function Color({role, label, brand, onSet}) {
  const hex = brand.colors[role], put = (raw) => { let v = raw.trim().toLowerCase(); if (v[0] !== "#") v = `#${v}`; if (/^#[0-9a-f]{3}$/.test(v)) v = `#${[...v.slice(1)].map((c) => c + c).join("")}`; return /^#[0-9a-f]{6}$/.test(v) ? (onSet(v), v === raw) : false }
  return <div className="brand-color"><label className="color-row"><input type="color" value={hex} aria-label={label} onChange={(e) => onSet(e.target.value)} />
    <i style={{background: hex}} /><i className="dk" style={{background: roleHex(brand, role, {dark: true})}} title="In dark mode" /><span>{label}{HELP[role] && <small>{HELP[role]}</small>}</span></label>
    <DraftInput className="hex" aria-label={`${label}, as a hex value`} value={hex} onApply={put} /></div>
}

function Font({role, label, brand, setLook}) {
  const id = useId()
  return <div className="field"><span><label htmlFor={id}>{label}</label></span><select id={id} value={brand.fonts[role]} style={{fontFamily: fontStack(brand.fonts[role])}} onChange={(e) => setLook({fonts: {[role]: e.target.value}})}><FontOptions /></select></div>
}

/* ---------- The email ---------- */

function Preview({brand, mjml, small, similar, setSimilar}) {
  const [phone, setPhone] = useState(true), [night, setNight] = useState(false), issues = useMemo(() => check(SAMPLE, brand).filter((i) => i.level === "fix"), [brand])
  const modes = small ? [night] : [false, true], [shots, wide] = useWidth(), width = small || phone ? 390 : 600
  // Light and dark side by side, a little smaller when they don't fit.
  const zoom = small ? 1 : Math.min(1, Math.max(0.5, (wide - 26) / 2 / width))
  return <main className="stage" aria-label="How your emails look">
    <div className="brand-bar">{small ? <Seg label="Mode" options={[[false, "Light"], [true, "Dark"]]} value={night} onPick={setNight} /> : <Seg label="Screen" options={[[true, "Phone"], [false, "Computer"]]} value={phone} onPick={setPhone} />}<MailApp fonts={brand.fonts} similar={similar} onPick={setSimilar} /></div>
    {issues.length > 0 && <ul className="checks brand-issues">{issues.map((i) => <li key={i.title + i.id} className="check"><b>{i.title}</b><span>{i.detail}</span></li>)}</ul>}
    <div className="brand-shots" ref={shots}>{modes.map((dark) => <figure key={String(dark)}>{!small && <figcaption>{dark ? "Dark mode" : "Light mode"}</figcaption>}<Shot brand={brand} similar={similar} mjml={mjml} dark={dark} width={width} zoom={zoom} /></figure>)}</div>
  </main>
}

// Redrawn in place, so picking a color doesn't flash. No scripts can run in it.
function Shot({brand, similar, mjml, dark, width, zoom}) {
  const frame = useRef(null), [height, setHeight] = useState(700)
  useEffect(() => {
    let gone = false
    toHtml(mjml, SAMPLE, brand, {preview: true, dark, similarFonts: similar, fontsAt: HERE}).then(({html}) => {
      const page = frame.current?.contentDocument
      if (gone || !page) return
      const next = new DOMParser().parseFromString(html, "text/html"), fit = () => { if (page.body) setHeight(page.body.scrollHeight) }
      next.querySelectorAll("a").forEach((a) => a.removeAttribute("href"))
      page.documentElement.innerHTML = next.documentElement.innerHTML
      page.documentElement.style.overflow = "hidden"; page.body.style.margin = 0
      page.querySelectorAll("img").forEach((img) => { img.onload = fit }); fit(); page.fonts.ready.then(fit)
    })
    return () => { gone = true }
  }, [brand, similar, mjml, dark, width])
  return <iframe ref={frame} className="brand-shot" sandbox="allow-same-origin" tabIndex={-1} title={`Sample email in ${dark ? "dark" : "light"} mode`} style={{width, height, zoom}} />
}
