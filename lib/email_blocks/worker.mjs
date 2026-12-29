// Compiles block emails for Rails. EmailBlocks::Worker (Ruby) keeps one of
// these running and sends it one JSON request per line; each gets one line back.
// It runs the same files as the editor, so the preview and the email agree.
//
//   node worker.mjs <path to the mjml package> <seconds to stay without work>
import {createInterface} from "node:readline"
import {createRequire} from "node:module"
import {pieces, validate} from "../../app/javascript/email_blocks/document.js"
import {toHtml} from "../../app/javascript/email_blocks/compile.js"
import {check} from "../../app/javascript/email_blocks/checks.js"
import {PLAIN} from "../../app/javascript/email_blocks/brand.js"

const require = createRequire(import.meta.url), send = process.stdout.write.bind(process.stdout)
// Only answers go to stdout; anything a library prints goes to the log.
console.log = console.info = console.warn = console.error
let mjml
const compiler = () => { mjml ||= require(process.argv[2]); return mjml.default || mjml }

// Quit after a while without work, to give the memory back. Rails starts another
// when it needs one, also if a request arrives just as this one quits.
// Quit too when Rails is gone: if it was killed while one of its forks still
// holds our input open, the loop at the bottom would never end.
const parent = process.ppid, idle = (Number(process.argv[3]) || 300) * 1000
let last = performance.now()
setInterval(() => { if (process.ppid !== parent || performance.now() - last > idle) process.exit() }, Math.min(1000, idle)).unref()

const actions = {
  validate: ({doc}) => ({errors: validate(doc)}),
  async compile({doc, brand, subject = ""}) {
    const errors = validate(doc)
    if (errors.length) return {errors}
    const full = {...doc, meta: {subject}}, kit = {...PLAIN, ...brand}
    const out = await toHtml(compiler(), full, kit)
    return {html: out.html, errors: out.errors.map((e) => ({path: "mjml", message: e.message || String(e)})), checks: check(full, kit, out.html), texts: pieces(full)}
  }
}

for await (const line of createInterface({input: process.stdin})) {
  let id = null, reply
  last = performance.now()
  try {
    const request = JSON.parse(line); id = request.id
    if (!Object.hasOwn(actions, request.action)) throw new Error(`unknown action ${request.action}`)
    reply = {id, ok: true, ...await actions[request.action](request)}
  } catch (e) { reply = {id, ok: false, error: e.message} }
  last = performance.now()
  send(JSON.stringify(reply) + "\n")
}
