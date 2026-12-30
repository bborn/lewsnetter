// The app's own fonts in the pages that make emails: loading them, choosing one,
// and seeing the email the way Gmail and Outlook show it.
import {FONTS, allFontFaces, isWebFont, similarFont} from "../email_blocks/brand.js"
import {Seg} from "./parts.jsx"

// The emails load them from the team's link host, which may not be set up yet.
export const HERE = `${location.origin}/fonts/`
// Once in the page itself: the small pictures of layouts can't load their own.
export const loadFonts = () => document.head.append(Object.assign(document.createElement("style"), {textContent: allFontFaces(HERE)}))

const ours = (fonts) => [...new Set([fonts.heading, fonts.body])].filter(isWebFont)
const and = (names) => [...new Set(names)].join(" and ")

export const FontOptions = () => <>
  <optgroup label="The same in every mail app">{FONTS.filter((f) => !isWebFont(f)).map((f) => <option key={f}>{f}</option>)}</optgroup>
  <optgroup label="Gmail and Outlook show a similar one">{FONTS.filter(isWebFont).map((f) => <option key={f} style={{fontFamily: `'${f}'`}}>{f}</option>)}</optgroup>
</>

// `similar` is whether the email is shown with the similar fonts.
export const MailApp = ({fonts, similar, onPick}) => ours(fonts).length > 0 &&
  <Seg label="Fonts as in" options={[[false, "Apple Mail"], [true, "Gmail"]]} value={similar} onPick={onPick} />

export function FontNote({fonts, similar, onPick}) {
  const names = ours(fonts)
  if (!names.length) return null
  return <p className="note font-note">Apple Mail shows {and(names)}. Gmail and Outlook show {and(names.map(similarFont))}. <button type="button" className="link" aria-pressed={similar} onClick={() => onPick(!similar)}>{similar ? "Show your fonts" : "See it that way"}</button></p>
}
