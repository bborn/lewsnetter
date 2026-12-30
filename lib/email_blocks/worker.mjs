// Compiles block emails and MJML for Rails. EmailBlocks::Worker (Ruby) keeps
// one of these running and sends it one JSON request per line; each gets one
// line back. It runs the same files as the editor, so the preview and the email agree.
//
//   node worker.mjs <path to the mjml package> <seconds to stay without work>
import {createInterface} from "node:readline"
import {createRequire} from "node:module"
import {Worker} from "node:worker_threads"
import {InvalidEdit, merge, pieces, validate, validateTheme} from "../../app/javascript/email_blocks/document.js"
import {kitFrom, toHtml} from "../../app/javascript/email_blocks/compile.js"
import {formStyle} from "../../app/javascript/email_blocks/brand.js"
import {check} from "../../app/javascript/email_blocks/checks.js"
import {startFrom} from "../../app/javascript/email_blocks/library.js"
import {edit, guide, restyle, start} from "../../app/javascript/email_blocks/agent.js"

const require = createRequire(import.meta.url), send = process.stdout.write.bind(process.stdout)
// Only answers go to stdout; anything a library prints goes to the log.
console.log = console.info = console.warn = console.error
let mjml
// mj-include reads files. MJML 5 ignores it unless asked; say so, in case a later one doesn't.
const compiler = () => {
  mjml ||= require(process.argv[2])
  return (source, options) => (mjml.default || mjml)(source, {...options, ignoreIncludes: true})
}
// Characters. A few KB of unclosed tags can make hundreds of MB.
const MAX_PAGE = 10e6
// What JavaScript says about a string over 512 MB. It is an answer about the email.
const tooLong = (e) => e instanceof RangeError && /string length/.test(e.message)

// Rails is our parent. If it was killed while one of its forks still holds our
// input open, the loop at the bottom would never end. A thread checks, because
// a stuck compile would hold up a timer here.
new Worker(`setInterval(() => { if (process.ppid !== ${process.ppid}) process.kill(process.pid, "SIGKILL") }, 1000)`, {eval: true}).unref()

// Quit after a while without work, to give the memory back. Rails starts another
// when it needs one, also if a request arrives just as this one quits.
const idle = (Number(process.argv[3]) || 300) * 1000
let last = performance.now()
setInterval(() => { if (performance.now() - last > idle) process.exit() }, Math.min(1000, idle)).unref()

// What an agent got wrong is an answer (`errors`), not a failure.
const orErrors = (work) => { try { return {...work(), errors: []} } catch (e) { if (e instanceof InvalidEdit) return {errors: e.errors}; throw e } }

const actions = {
  // Loads the compiler. A problem with it is for the request that needs it.
  async warm() {
    try { await compiler()("<mjml><mj-body><mj-section><mj-column><mj-text>x</mj-text></mj-column></mj-section></mj-body></mjml>", {beautify: true}) } catch {}
    return {}
  },
  edit: ({doc, ops, brand, plainly}) => orErrors(() => edit(doc, ops, kitFrom(brand), {plainly})),
  start: ({blocks}) => orErrors(() => ({doc: start(blocks)})),
  start_from: ({template, brand, drawings}) => startFrom(compiler(), template, brand, drawings),
  guide: ({types, brand}) => orErrors(() => ({guide: guide(types, kitFrom(brand))})),
  restyle: ({look, patch}) => orErrors(() => ({look: merge(look, restyle(patch, kitFrom(look)))})),
  validate: ({doc}) => ({errors: validate(doc)}),
  form_style: ({brand}) => ({style: formStyle(kitFrom(brand))}),
  look: ({look}) => ({errors: validateTheme(look, "look")}),
  async compile({doc, brand, subject = ""}) {
    const errors = validate(doc)
    if (errors.length) return {errors}
    const full = {...doc, meta: {subject}}, kit = kitFrom(brand)
    const out = await toHtml(compiler(), full, kit)
    return {html: out.html, errors: out.errors.map((e) => ({path: "mjml", message: e.message || String(e)})), checks: check(full, kit, out.html), texts: pieces(full)}
  },
  // Bad MJML is an answer (`invalid`), not a failure of this process.
  async mjml({mjml, options}) {
    const render = compiler()
    try {
      const out = await render(mjml, options)
      if (out.html.length > MAX_PAGE) return {megabytes: Math.round(out.html.length / 1e6)}
      return {html: out.html, warnings: out.errors.map((e) => e.formattedMessage)}
    } catch (e) { if (tooLong(e)) throw e; return {invalid: String(e)} }
  }
}

for await (const line of createInterface({input: process.stdin})) {
  let id = null, answer
  last = Infinity // busy
  try {
    const request = JSON.parse(line); id = request.id
    if (!Object.hasOwn(actions, request.action)) throw new Error(`unknown action ${request.action}`)
    answer = JSON.stringify({id, ok: true, ...await actions[request.action](request)})
  } catch (e) { answer = JSON.stringify(tooLong(e) ? {id, ok: true, megabytes: "over 500"} : {id, ok: false, error: e.message}) }
  last = performance.now()
  send(answer + "\n")
}
