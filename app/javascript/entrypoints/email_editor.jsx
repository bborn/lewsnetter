// The block email editor and the brand kit: pages of their own, rendered by
// Account::Campaigns::EditorsController and Account::BrandKitsController. One
// file, because both need React and the MJML compiler.
import {createRoot} from "react-dom/client"
import {createConsumer} from "@rails/actioncable"
import mjmlModule from "mjml-browser"
import {App} from "../email_editor/app.jsx"
import {Editor} from "../email_editor/editor.js"
import {loadFonts} from "../email_editor/fonts.jsx"
import {BrandKit} from "../brand_kit/app.jsx"
import "../email_editor/editor.css"

const mjml = mjmlModule.default || mjmlModule
const page = (id) => JSON.parse(document.getElementById(`${id}-data`).textContent)

loadFonts()
const root = document.getElementById("email-editor"), brand = document.getElementById("brand-kit")
if (root) {
  root.editor = new Editor(page("email-editor"), mjml, createConsumer()) // for the system tests
  createRoot(root).render(<App editor={root.editor} />)
}
if (brand) createRoot(brand).render(<BrandKit page={page("brand-kit")} mjml={mjml} />)
