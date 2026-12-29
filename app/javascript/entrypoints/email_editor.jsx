// The block email editor: a page of its own, rendered by
// Account::Campaigns::EditorsController.
import {createRoot} from "react-dom/client"
import mjmlModule from "mjml-browser"
import {App} from "../email_editor/app.jsx"
import {Editor} from "../email_editor/editor.js"
import "../email_editor/editor.css"

const root = document.getElementById("email-editor")
const editor = new Editor(JSON.parse(document.getElementById("email-editor-data").textContent), mjmlModule.default || mjmlModule)
root.editor = editor // for the system tests
createRoot(root).render(<App editor={editor} />)
