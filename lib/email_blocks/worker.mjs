// Compiles block emails for Rails. EmailBlocks::Worker (Ruby) keeps one of
// these running and sends it one JSON request per line; each gets one line back.
// It runs the same files as the editor, so the preview and the email agree.
//
//   node worker.mjs <path to the mjml package>
import {createInterface} from "node:readline"
import {createRequire} from "node:module"
import {validate} from "../../app/javascript/email_blocks/document.js"
import {toHtml} from "../../app/javascript/email_blocks/compile.js"
import {check} from "../../app/javascript/email_blocks/checks.js"
import {PLAIN} from "../../app/javascript/email_blocks/brand.js"

const require = createRequire(import.meta.url), send = process.stdout.write.bind(process.stdout)
// Only answers go to stdout; anything a library prints goes to the log.
console.log = console.info = console.warn = console.error
let mjml
const compiler = () => { mjml ||= require(process.argv[2]); return mjml.default || mjml }

// Rails is our parent. If it was killed while one of its forks still holds our
// input open, the loop at the bottom would never end.
const parent = process.ppid
setInterval(() => { if (process.ppid !== parent) process.exit() }, 1000).unref()

const actions = {
  validate: ({doc}) => ({errors: validate(doc)}),
  async compile({doc, brand, subject = ""}) {
    const errors = validate(doc)
    if (errors.length) return {errors}
    const full = {...doc, meta: {subject}}, kit = {...PLAIN, ...brand}
    const out = await toHtml(compiler(), full, kit)
    return {html: out.html, errors: out.errors.map((e) => ({path: "mjml", message: e.message || String(e)})), checks: check(full, kit, out.html)}
  }
}

for await (const line of createInterface({input: process.stdin})) {
  let id = null, reply
  try {
    const request = JSON.parse(line); id = request.id
    if (!Object.hasOwn(actions, request.action)) throw new Error(`unknown action ${request.action}`)
    reply = {id, ok: true, ...await actions[request.action](request)}
  } catch (e) { reply = {id, ok: false, error: e.message} }
  send(JSON.stringify(reply) + "\n")
}
