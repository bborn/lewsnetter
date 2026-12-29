// The step that puts our colours and fonts in --brand-* variables.
// Run by test/lib/brand_tokens_test.rb, or: node --test "test/javascript/*.test.mjs"
import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import postcss from "postcss"
import tailwindcss from "tailwindcss"
import colors from "tailwindcss/colors.js"
import brandTokens from "../../postcss-brand-tokens.js"

const {strip} = brandTokens
const read = (path) => fs.readFileSync(new URL(`../../${path}`, import.meta.url), "utf8")

const tailwind = (classes) => tailwindcss({
  content: [{raw: `<a class="${classes}">`, extension: "html"}],
  darkMode: "selector",
  theme: {extend: {
    colors: {primary: {500: "var(--primary-500)", 600: "var(--primary-600)"}, base: colors.zinc},
    fontFamily: {sans: ["Geist", "sans-serif"], mono: ['"Geist Mono"', "monospace"]}
  }}
})
const build = async (classes, plugins = [brandTokens()], css = "@tailwind utilities;") =>
  (await postcss([tailwind(classes), ...plugins]).process(css, {from: undefined})).root

// The variables in the one rule the class makes, first choice first.
const variables = async (name, prop) => {
  let found
  ;(await build(name)).walkDecls(prop, (decl) => { found ||= decl.value })
  return [...found.matchAll(/var\(--brand-([a-z-]+)/g)].map((m) => m[1]).filter((v) => !v.startsWith("scope-"))
}

test("a shade gets the variable for its job, which can differ in dark mode", async () => {
  const cases = [
    ["text-zinc-900", "color", "text"], ["dark:bg-zinc-900", "background-color", "card"],
    ["dark:text-zinc-100", "color", "text"], ["bg-zinc-100", "background-color", "fill"],
    ["bg-white", "background-color", "card"], ["bg-zinc-50", "background-color", "page"],
    ["text-zinc-500", "color", "text-muted"], ["dark:text-zinc-400", "color", "text-muted"],
    ["border-zinc-200", "border-color", "border"], ["dark:border-zinc-800", "border-color", "border"],
    ["border-zinc-300", "border-color", "field-border"],
    ["bg-orange-600", "background-color", "button"], ["bg-primary-500", "background-color", "button"],
    ["hover:bg-orange-700", "background-color", "button-hover"], ["text-white", "color", "button-label"],
    // The sending setup's buttons: black in light mode, white in dark mode.
    ["bg-zinc-900", "background-color", "button"], ["dark:bg-zinc-50", "background-color", "button"],
    ["dark:text-zinc-900", "color", "button-label"],
    ["text-orange-700", "color", "link"], ["focus:border-orange-500", "border-color", "focus"],
    ["text-emerald-700", "color", "success"], ["dark:bg-amber-950/40", "background-color", "warning-wash"],
    ["border-rose-200", "border-color", "error-border"], ["bg-blue-50", "background-color", "info-wash"]
  ]
  for (const [name, prop, variable] of cases) assert.equal((await variables(name, prop))[0], variable, name)
})

test("see-through classes keep their opacity, and get the tint, not the solid colour", async () => {
  const css = (await build("bg-orange-500/20")).toString()
  assert.match(css, /background-color: var\(--brand-accent-wash, rgb\(249 115 22 \/ 0\.2\)\)/)
})

test("a label's weight can be set, other weights can't", () => {
  const weights = (css) => postcss([brandTokens()]).process(css, {from: undefined}).root.toString().match(/font-weight: [^;}]+/)[0].trim()
  assert.equal(weights(".eyebrow { text-transform: uppercase; font-weight: 500 }"), "font-weight: var(--brand-label-weight, 500)")
  assert.equal(weights(".title { font-weight: 600 }"), "font-weight: 600")
})

test("email previews stay white and other people's widgets are left alone", async () => {
  assert.doesNotMatch((await build("bg-[#fff]")).toString(), /var\(--brand/)
  const widget = ".CodeMirror { color: #000; background: #fff }"
  assert.equal(postcss([brandTokens()]).process(widget, {from: undefined}).root.nodes[0].toString(), widget)
})

test("in dark mode a link asks for the colour of its class before the link colour", async () => {
  const css = (await build("text-white", undefined, ".dark a { color: rgb(244 244 245) } @tailwind utilities;")).toString()
  assert.match(css, /\.dark a \{ color: var\(--brand-ink, var\(--brand-link, rgb\(244 244 245\)\)\)/)
  assert.match(css, /--brand-ink: var\(--brand-scope-on-panel, var\(--brand-button-label, var\(--brand-scope-plain\)\)\)/)
  // A class whose variable isn't set keeps today's colour, not the link's.
  assert.match(css, /--brand-scope-plain: rgb\(244 244 245\)/)
  // Or a paragraph's colour would reach the links in it.
  assert.match(css, /@property --brand-ink \{\s*syntax: "\*";\s*inherits: false/)
})

// Every class and hand-written rule of ours that has a colour in it.
const source = () => {
  const files = ["app/views", "app/helpers", "app/javascript"].flatMap((dir) =>
    fs.readdirSync(new URL(`../../${dir}`, import.meta.url), {recursive: true, withFileTypes: true})
      .filter((f) => f.isFile()).map((f) => `${f.parentPath}/${f.name}`))
  return files.map((file) => fs.readFileSync(file, "utf8")).join("\n").replace(/[<>"'`]/g, " ")
}
const ownCss = () => `@tailwind components; @tailwind utilities;
  @layer components { .badge {} }
  ${read("app/assets/stylesheets/application.css").replace(/@import.*;/g, "")}`

test("with no variable set, the CSS is exactly what it is without the step", async () => {
  const [plain, wrapped] = await Promise.all([build(source(), [], ownCss()), build(source(), undefined, ownCss())])
  assert.notEqual(wrapped.toString(), plain.toString())
  assert.equal(strip(wrapped).toString(), strip(plain).toString())
})

test("the app's CSS build runs the step, straight after Tailwind", () => {
  assert.match(read("postcss.config.js"), /require\('tailwindcss'\),\s*require\('\.\/postcss-brand-tokens'\)/)
})

test("we set none of the variables, and the docs list every one", async () => {
  const used = new Set(), set = new Set()
  ;(await build(source(), undefined, ownCss())).walkDecls((decl) => {
    for (const [, name] of decl.value.matchAll(/var\(--brand-([a-z-]+)/g)) used.add(name)
    if (decl.prop.startsWith("--brand-")) set.add(decl.prop.replace("--brand-", ""))
  })
  const internal = (name) => name === "ink" || name.startsWith("scope-")
  assert.deepEqual([...set].filter((name) => !internal(name)), [])

  const table = read("docs/self-hosting.md").split("| Variable |")[1].split("\n\n")[0]
  const documented = [...table.matchAll(/`--brand-([a-z-]+)`/g)].map((m) => m[1])
  assert.deepEqual(documented.sort(), [...used].filter((name) => !internal(name)).sort())
})
