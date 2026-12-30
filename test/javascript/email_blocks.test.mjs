// The rules and the compiler for block emails, without Rails.
// Run by test/services/email_blocks_test.rb, or: node --test "test/javascript/*.test.mjs"
import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import mjmlModule from "mjml"
import {History, InvalidEdit, apply, find, pieces, validate, walk} from "../../app/javascript/email_blocks/document.js"
import {BLOCKS, make} from "../../app/javascript/email_blocks/registry.js"
import {compile, kitFrom, toHtml, bytes, CLIP} from "../../app/javascript/email_blocks/compile.js"
import {check} from "../../app/javascript/email_blocks/checks.js"
import {clean, fillTags, plain, reads, withoutTags} from "../../app/javascript/email_blocks/markup.js"
import {FONTS, PLAIN, WEB_FONTS, buttonOn, contrast, fontStack, recolor, roleHex, textOn} from "../../app/javascript/email_blocks/brand.js"
import {FONT_FILES} from "../../app/javascript/email_blocks/font_files.js"

const mjml = mjmlModule.default || mjmlModule
const shop = () => JSON.parse(fs.readFileSync(new URL("../fixtures/files/email_blocks/shop.json", import.meta.url)))
const kit = {...PLAIN, name: "Northlight", address: "118 Quay Street, Duluth, MN 55802"}
const render = (doc, opts) => toHtml(mjml, {meta: {subject: "Hi"}, ...doc}, kit, opts)
const block = (type, props, style, mobile) => ({v: 1, blocks: [make(type, props, style, mobile)]})
const wrong = (doc) => validate(doc).map((e) => `${e.path}: ${e.message}`).join("\n")

test("a full email is valid MJML, small, with live text, alt text and a way out", async () => {
  const doc = shop(); assert.deepEqual(validate(doc), [])
  const {html, errors} = await render(doc)
  assert.deepEqual(errors, []); assert.ok(bytes(html) < CLIP * 0.6)
  assert.match(html, /\{\{ unsubscribe_url \}\}/); assert.ok(html.includes(kit.address))
  const words = plain(html.replace(/<head[\s\S]*?<\/head>/, "").replace(/<!--[\s\S]*?-->/g, ""))
  for (const {block: b} of walk(doc.blocks)) if (b.props.text) assert.ok(words.includes(plain(b.props.text)), b.id)
  for (const [img] of html.matchAll(/<img[^>]*>/g)) assert.match(img, /\balt="/)
})

test("every block type renders on its own", async () => {
  for (const type of Object.keys(BLOCKS)) {
    const doc = type === "columns" ? block(type, {columns: [[make("text")], [make("text")]]}) : block(type, type === "image" ? {src: "https://a.example/a.jpg", alt: "a"} : {})
    assert.deepEqual(validate(doc), [], type); assert.deepEqual((await render(doc)).errors, [], type)
  }
})

test("anything that is not a document is refused with a reason, and never throws", () => {
  for (const doc of [null, [], "x", 3, {}, {v: 2, blocks: []}, {v: 1, blocks: {}}, {v: 1, blocks: [null]}, {v: 1, blocks: [{id: "ab", type: "text"}]}, {v: 1, blocks: [{id: "ab", type: "constructor", props: {}, style: {}}]},
    {v: 1, blocks: [{...make("text"), columns: [[make("text")]]}]}, {v: 1, blocks: [make("columns", {columns: [[make("columns")], []]})]}, {v: 1, blocks: [], extra: 1}, {v: 1, blocks: Array.from({length: 301}, () => make("divider"))},
    {v: 1, blocks: [], theme: {colors: {primary: "red"}}}, {v: 1, blocks: [], theme: {fonts: {body: "x;}"}}}, {v: 1, blocks: [], theme: {address: "x"}}]) assert.ok(wrong(doc), JSON.stringify(doc)?.slice(0, 80))
})

test("values that could break out of the email are refused", () => {
  const bad = [["button", {href: "javascript:alert(1)"}], ["image", {src: "http://a.example/x.jpg"}], ["image", {src: "https://a.example/x\" onerror=\"y"}], ["image", {src: "data:image/png;base64,x"}], ["social", {links: [["a", "javascript:x"]]}], ["button", {href: ["https://a"]}], ["heading", {level: 9}], ["text", {constructor: "x"}]]
  for (const [type, props] of bad) assert.ok(wrong(block(type, props)), JSON.stringify(props))
  for (const style of [{bg: "red;}"}, {size: "12"}, {size: 900}, {toString: 1}]) assert.ok(wrong(block("text", {}, style)), JSON.stringify(style))
  assert.ok(wrong({v: 1, blocks: [{...make("text"), id: "a}b{"}]}))
  assert.ok(wrong(block("text", {}, {}, {color: "primary"})))
  const two = make("text"); assert.match(wrong({v: 1, blocks: [two, two]}), /used twice/)
})

test("text keeps formatting tags only, even when it is broken on purpose", () => {
  assert.equal(clean('<p onclick="x()">Hi <b>you</b><script>bad()</script><img src=x onerror=y> <a href="javascript:x" style="z">go</a></p>'), '<p>Hi <strong>you</strong> <a href="#">go</a></p>')
  for (const text of ["<img src=x onerror=alert(1) ", "<<script>script>alert(1)</script>", '<a href="x><img src=y onerror=z>', "<scr<script></script>ipt>x", '<a title=">" href="https://a.example" onclick=x>a</a>', "<svg/onload=x>", "<img\nsrc=x\nonerror=y>"]) {
    const out = clean(text)
    assert.doesNotMatch(out, /<(?!\/?(p|br|strong|em|u|a|ul|ol|li)\b)/i, out); assert.doesNotMatch(out.replace(/<a href="[^"]*">/g, ""), /<[^>]*\son\w+=/i, out)
  }
  assert.equal(clean("2 < 3 & <em>ok</em>"), "2 &lt; 3 & <em>ok</em>")
})

test("subscriber.* tags are checked like the plain ones: a missing fallback is worth a look, a fallback is fine", () => {
  const gaps = (text) => check({...block("text", {text}), meta: {subject: "Hi"}}, kit).filter((c) => /no fallback/.test(c.title)).map((c) => c.level)
  for (const name of ["first_name", "subscriber.first_name", "subscriber.attributes.plan"]) {
    assert.deepEqual(gaps(`<p>Hi {{ ${name} }}</p>`), ["fix"], name)
    assert.deepEqual(gaps(`<p>Hi {{ ${name} | default: "there" }}</p>`), [], name)
  }
})

test("edits are all or nothing, and undo is exact", () => {
  const h = new History(shop()), was = JSON.stringify(h.doc), id = h.doc.blocks[2].id
  assert.throws(() => apply(h.doc, [{op: "update", id, props: {text: "New"}}, {op: "update", id, style: {size: 900}}]), InvalidEdit)
  for (let i = 0; i < 60; i++) h.commit([[{op: "update", id, props: {text: `T${i}`}}], [{op: "move", id, to: {index: i % 5}}], [{op: "insert", block: make("divider"), to: {index: i % 4}}]][i % 3])
  const end = JSON.stringify(h.doc)
  while (h.canUndo) h.undo(); assert.equal(JSON.stringify(h.doc), was)
  while (h.canRedo) h.redo(); assert.equal(JSON.stringify(h.doc), end)
})

test("undoing an agent's run keeps what the person changed since", () => {
  const h = new History(shop()), [x, y] = [h.doc.blocks[2].id, h.doc.blocks[3].id], was = find(h.doc, x).block.props.text
  h.commit([{op: "update", id: x, props: {text: "Agent"}}], {by: "agent", run: "r"}); h.commit([{op: "update", id: y, props: {text: "<p>Mine</p>"}}])
  assert.deepEqual(h.undoRun("r").kept, []); assert.equal(find(h.doc, x).block.props.text, was); assert.equal(find(h.doc, y).block.props.text, "<p>Mine</p>")
})

test("undoing a run never takes out the person's own work", () => {
  const h = new History({v: 1, blocks: [make("text")]}), run = {by: "agent", run: "r"}
  const cols = make("columns", {columns: [[make("text")], [make("text")]]}), mine = make("heading", {text: "Mine"})
  h.commit([{op: "insert", block: cols}], run); h.commit([{op: "insert", block: mine, to: {parent: cols.id, column: 0}}])
  assert.deepEqual(h.undoRun("r").kept, [cols.id]); assert.equal(find(h.doc, mine.id).block.props.text, "Mine")
})

test("undoing a run puts the number of columns back", () => {
  const cols = make("columns", {columns: [[make("text")], [make("text")]]}), h = new History({v: 1, blocks: [cols]}), was = JSON.stringify(h.doc)
  const three = structuredClone(cols); three.columns.push([make("text")])
  h.commit([{op: "set", id: cols.id, block: three}], {by: "agent", run: "r"}); h.commit([{op: "insert", block: make("divider")}])
  h.undoRun("r"); h.commit([{op: "remove", id: h.doc.blocks[1].id}]); assert.equal(JSON.stringify(h.doc), was)
})

test("moves can't lose a block, and bad operations are refused", () => {
  const cols = make("columns", {columns: [[make("text")], []]}), doc = {v: 1, blocks: [cols, make("text"), make("divider")]}, [, second, last] = doc.blocks
  for (const to of [{parent: cols.id, column: 0}, {after: cols.columns[0][0].id}]) assert.throws(() => apply(doc, [{op: "move", id: cols.id, to}]), /inside itself/)
  assert.deepEqual(apply(doc, [{op: "move", id: second.id, to: {}}]).blocks.map((b) => b.id), [cols.id, last.id, second.id])
  assert.throws(() => apply(doc, [{op: "toString"}]), InvalidEdit); assert.throws(() => apply(doc, [null]), InvalidEdit)
  assert.equal(apply(doc, [{op: "meta", patch: {subject: "Hi"}}]).meta.subject, "Hi")
})

test("whatever passes the rules compiles, with as little as they allow", async () => {
  for (const [type, def] of Object.entries(BLOCKS)) {
    const needs = Object.fromEntries(Object.entries(def.content).filter(([, f]) => f.required).map(([k]) => [k, def.defaults.props[k]]))
    const b = {id: "least", type, props: needs, style: {}, ...(type === "columns" ? {columns: [[], []]} : {})}
    if (type === "image") b.props.src = "https://a.example/a.jpg"
    assert.deepEqual(validate({v: 1, blocks: [b]}), [], type); assert.deepEqual((await render({v: 1, blocks: [b]})).errors, [], type)
    for (const k of Object.keys(needs)) assert.match(wrong({v: 1, blocks: [{...b, props: {...needs, [k]: undefined}}]}), /can't be empty/)
  }
  assert.match(wrong({v: 1, blocks: [{id: "hh", type: "heading", props: {text: "x"}, style: {}}]}), /level: is missing/)
  assert.ok(wrong(block("text", {}, {size: null}))); assert.ok(wrong(block("social", {links: null})))
})

test("merge tags don't count toward a length, and image addresses may hold them", () => {
  assert.equal(withoutTags('Hi {{ first_name | default: "you" }}{% if a %}, b{% endif %} {{ open'), "Hi , b {{ open")
  assert.equal(wrong(block("button", {text: '{{ first_name | default: "Friend" }}, ' + "x".repeat(50), href: "https://a.example"})), "")
  assert.match(wrong(block("button", {text: "x".repeat(61), href: "https://a.example"})), /60 characters or fewer, not counting merge tags, got 61/)
  for (const src of ["https://a.example/{{ first_name }}.png", "{{ photo }}", '{{ photo | default: "https://a.example/x.png" }}']) assert.equal(wrong(block("image", {src})), "", src)
  for (const src of ["https://a.example/a b.png", "{{ photo }} x", '{{ photo }}"x', "http://a.example/{{ x }}", "x{{ photo }}"]) assert.ok(wrong(block("image", {src})), src)
})

test("no text can make the rules slow", () => {
  const started = performance.now()
  for (const bit of ["{{ x }}", "{{%}", "<", "<!--", "<style ", "<script>", '<a "', "<a '", "{{", "{%", "<p", "</script"]) for (const end of ["", ">"]) {
    const text = bit.repeat(49_000 / bit.length) + end
    clean(text); plain(text); withoutTags(text); validate(block("text", {text}))
  }
  assert.ok(performance.now() - started < 3000, `${performance.now() - started} ms`)
  assert.match(wrong(block("text", {text: "x".repeat(50_001)})), /under 50 KB/)
})

test("text on every brand color is readable, light and dark", () => {
  for (const fill of ["primary", "accent", "ink", "muted", "paper", "tint", "canvas"]) for (const dark of [false, true])
    assert.ok(contrast(roleHex(PLAIN, textOn(PLAIN, fill), {dark}), roleHex(PLAIN, fill, {dark, fill: true})) >= 4.5, `${fill} ${dark ? "dark" : "light"}`)
})

// MJML repeats the light color on a div inside the body.
test("in dark mode the space beside the email is dark too", async () => {
  const {html} = await render(block("text", {text: "<p>Hi</p>"}))
  assert.match(html, /<body[^>]*class="body-bg"[^>]*>\s*<div[^>]*background-color/)
  assert.ok(html.split("prefers-color-scheme:dark")[1].includes(`.body-bg>div{background-color:${PLAIN.dark.canvas}!important}`))
})

test("alt text can be read while images are blocked, on any background, light and dark", async () => {
  for (const bg of ["paper", "ink", "primary"]) for (const dark of [false, true]) {
    const {html} = await render(block("image", {src: "https://a.example/a.jpg", alt: "Bowls"}, {bg}), {dark})
    const role = html.match(/class="[^"]*\balt-(\w+)/)[1]
    const color = [...html.matchAll(new RegExp(`\\.alt-${role} img\\{color:(#\\w+)`, "g"))].at(dark ? -1 : 0)[1]
    assert.ok(contrast(color, roleHex(PLAIN, bg, {dark, fill: true})) >= 4.5, `${bg} ${dark ? "dark" : "light"} ${color}`)
  }
})

test("lists and labels show the words, never the tag", () => {
  const text = '<p>Hi {{ first_name | default: "there" }}, <b>welcome</b></p>'
  assert.equal(reads(text, {first_name: "Ada"}), "Hi Ada, welcome")
  assert.equal(reads(text), "Hi there, welcome"); assert.equal(reads(null), "")
})

test("a tag named after something every object has is an ordinary missing detail", () => {
  for (const name of ["constructor", "toString", "hasOwnProperty", "__proto__"]) {
    const seen = [], html = fillTags(`<p>{{ ${name} }}</p>`, {plan: "Pro"}, (value, tag, missing) => { seen.push([value, tag, missing]); return value })
    assert.equal(html, "<p></p>"); assert.deepEqual(seen, [["", name, true]])
    assert.equal(reads(`{{ ${name} | default: "none" }}`, {}), "none")
  }
  assert.equal(reads("{{ constructor }}", {constructor: "Ada"}), "Ada")
})

const AT = "https://news.example.com/fonts/"
const dressed = (heading, body, more) => ({...kit, headingWeight: 400, fonts: {heading, body}, fontsAt: AT, ...more})
const faces = (html) => [...html.matchAll(/@font-face\{[^}]*\}/g)].map(([face]) => [face.match(/family:'([^']*)'/)[1], face.match(/weight:([\d ]+)/)[1] + (face.includes("italic") ? "i" : "")].join(" "))

test("no font comes from Google, and none is loaded that isn't used", async () => {
  for (const font of FONTS) for (const preview of [false, true]) {
    const d = {...shop(), theme: {fonts: {heading: font, body: font}}}
    d.blocks.push(make("text", {text: "<p>font-family: Ubuntu, Roboto, Lato, 'Open Sans'</p>"}))
    const {html} = await toHtml(mjml, d, {...kit, fontsAt: AT}, {preview})
    assert.doesNotMatch(html, /googleapis|gstatic|@import|rel="stylesheet"/i); assert.equal(html.includes("@font-face"), !!WEB_FONTS[font])
  }
  assert.match(wrong({v: 1, blocks: [], theme: {fonts: {body: "Roboto"}}}), /must be one of Georgia/)
  const doc = {meta: {subject: "Hi"}, v: 1, blocks: [make("heading", {text: "Hello"}), make("text", {text: "<p>Hi</p>"})]}
  const load = async (d, brand, opts) => faces((await toHtml(mjml, d, brand, opts)).html)
  assert.deepEqual(await load(doc, dressed("Fraunces", "Instrument Sans")), ["Fraunces 400", "Instrument Sans 400"])
  assert.deepEqual(await load(doc, dressed("Fraunces", "Helvetica", {headingWeight: 700})), ["Fraunces 700"])
  assert.deepEqual(await load({...doc, blocks: [make("text", {text: "<p><strong>Hi</strong> <em>you</em></p>"}), make("button", {text: "Go"})]}, dressed("Fraunces", "Literata")), ["Literata 400", "Literata 400i", "Literata 700", "Literata 700i"])
  assert.deepEqual(await load(doc, dressed("Fraunces", "Instrument Sans"), {similarFonts: true}), [])
  assert.deepEqual(await load(doc, dressed("Fraunces", "Instrument Sans", {fontsAt: undefined})), [])
  for (const at of ["javascript:x/fonts/", "https://a.example/fonts/x);}", "https://a.example", "https:///fonts/"]) assert.deepEqual(await load(doc, dressed("Fraunces", "Literata", {fontsAt: at})), [])
})

test("a headline font with one weight is never thickened or slanted by a mail app", async () => {
  const {html} = await toHtml(mjml, {meta: {subject: "Hi"}, ...block("heading", {text: "So <em>good</em>"})}, dressed("Gloock", "Helvetica", {headingWeight: 700}))
  assert.deepEqual(faces(html), ["Gloock 400 700", "Gloock 400 700i"])
})

test("Outlook never sees a font file, and is told the similar font for each part", async () => {
  const {html} = await toHtml(mjml, shop(), dressed("Fraunces", "Instrument Sans"))
  // What Outlook on Windows reads: its own comments, and nothing it is told to skip.
  const outlook = html.replace(/<!--\[if !mso\]><!-->[\s\S]*?<!--<!\[endif\]-->/g, "")
  assert.doesNotMatch(outlook, /@font-face|woff/)
  assert.match(outlook, /<!--\[if mso\]><style type="text\/css">\*\{font-family:Helvetica, Arial, sans-serif!important\}.*\.fh \*\{font-family:Georgia, 'Times New Roman', serif!important\}<\/style><!\[endif\]-->/)
  assert.match(html, /class="[^"]*\bfh\b[^"]*"/)
  // Only the heading font is ours: the rest stays as written.
  const one = (await toHtml(mjml, shop(), dressed("Fraunces", "Courier New"))).html
  assert.match(one, /<!--\[if mso\]><style type="text\/css">\.fh \*\{/)
})

test("the fonts have a style block of their own, after the phone and dark rules", async () => {
  const {html} = await toHtml(mjml, shop(), dressed("Fraunces", "Instrument Sans")), blocks = [...html.matchAll(/<style[^>]*>([\s\S]*?)<\/style>/g)].map(([, css]) => css)
  assert.equal(blocks.filter((css) => css.includes("@font-face")).length, 1)
  const at = blocks.findIndex((css) => css.includes("@font-face"))
  assert.doesNotMatch(blocks[at], /@media/); assert.ok(blocks.findIndex((css) => css.includes("prefers-color-scheme:dark")) < at)
  // Without them the email is the same.
  const strip = (s) => s.replace(/<!--\[if !mso\]><!--><style type="text\/css">@font-face[\s\S]*?<!\[endif\]-->\s*<!--\[if mso\]><style type="text\/css">[\s\S]*?<!\[endif\]-->/, "")
  assert.match(strip(html), /prefers-color-scheme:dark/); assert.match(strip(html), /max-width:479px/); assert.doesNotMatch(strip(html), /@font-face/)
  // Two fonts in all their kinds are a small part of what Gmail shows.
  assert.ok(bytes(html) - bytes(strip(html)) < 2500); assert.ok(bytes(html) < CLIP * 0.65)
})

test("every font has a similar one, files for its kinds, and a name that is safe in a style", () => {
  assert.deepEqual(Object.keys(FONT_FILES).sort(), Object.keys(WEB_FONTS).sort())
  for (const [name, like] of Object.entries(WEB_FONTS)) {
    assert.match(name, /^[A-Z][A-Za-z ]+$/); assert.ok(FONTS.includes(like) && !WEB_FONTS[like]); assert.ok(fontStack(name).includes(fontStack(like)))
    assert.ok(FONT_FILES[name][400]); assert.ok(FONTS.includes(name))
  }
})

test("the sample email is ready to send", async () => {
  const {html} = await render(shop()); assert.deepEqual(check({...shop(), meta: {subject: "Hi"}}, kit, html).filter((c) => c.level === "stop"), [])
})

test("phone settings stay inside the phone rule, and problems are reported", () => {
  const doc = block("heading", {text: "Hi", level: 1}, {}, {size: 20}), out = compile({...doc, meta: {}}, kit)
  assert.match(out.split('@media (prefers-color-scheme:dark)')[0], /@media \(max-width:479px\)\{.*font-size:20px!important\}\}$/)
  const titles = check({...doc, meta: {subject: "Hi"}}, kit).map((i) => i.title); assert.ok(titles.includes("No unsubscribe link"))
})

test("links with no address stop a send", () => {
  const stops = (...blocks) => check({v: 1, blocks, meta: {subject: "x"}}, {...PLAIN, address: "1 Main St"}).filter((c) => c.level === "stop").map((c) => c.title)
  const footer = make("footer")
  assert.deepEqual(stops(make("button", {text: "Go", href: "https://"}), footer), ["“Go” goes nowhere"])
  assert.deepEqual(stops(make("social", {links: [["Shop", "https://"], ["Blog", "https://blog.example"]]}), footer), ["“Shop” goes nowhere"])
  assert.deepEqual(stops(make("button", {text: "Write", href: "mailto:a@b.example"}), footer), [])
})

test("the pieces Rails checks are the words as they go into the email", () => {
  const texts = (type, text) => pieces(block(type, {text})).map((p) => p.text)
  assert.deepEqual(texts("heading", "<p>One</p><ul><li><strong>two</strong></li></ul>"), ["One<strong>two</strong>"])
  assert.deepEqual(texts("text", "<p>One</p><p>two</p>"), ["<p>One</p><p>two</p>"])
})

/* ---------- The brand kit ---------- */

const logo = {src: "https://a.example/day.png", dark: "https://a.example/night.png", width: 180, tone: "dark"}
const branded = (more) => kitFrom({name: "Northlight", address: kit.address, ...more})
const draw = async (brand, ...of) => (await toHtml(mjml, {v: 1, blocks: [make(...of)], meta: {subject: "Hi"}}, brand)).html
const said = (brand, ...of) => check({v: 1, blocks: [make(...of)], meta: {subject: "Hi"}}, brand).map((c) => c.title)

test("a kit keeps the plain look for everything it doesn't say", () => {
  const brand = branded({colors: {primary: "#7c2d12"}, button: {radius: 0}})
  assert.equal(brand.colors.primary, "#7c2d12"); assert.equal(brand.colors.ink, PLAIN.colors.ink)
  assert.deepEqual(brand.button, {...PLAIN.button, radius: 0}); assert.equal(brand.logo, null)
})

test("any brand color stays readable in light and dark, and keeps its hue in dark mode", async () => {
  const hue = (hex) => { const [r, g, b] = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16)); return Math.atan2(Math.sqrt(3) * (g - b), 2 * r - g - b) }
  const seen = ["#000000", "#ffffff", "#ff0000", "#ffff00", "#00ff00", "#0000ff", "#1d4ed8", "#ea580c", "#fde68a", "#14532d", "#808080", "#ff69b4", "#4774e1", "#cd4a96", "#05ffe4"]
  for (const hex of seen) for (const role of ["primary", "accent"]) {
    const brand = kitFrom(recolor(role, hex, PLAIN)), doc = {v: 1, meta: {subject: "Hi"}, blocks: ["heading", "text", "button", "quote", "footer"].flatMap((type) => [make(type, type === "button" ? {href: "https://a.example"} : {}, {bg: role}), make(type, type === "button" ? {href: "https://a.example"} : {})])}
    assert.deepEqual(check(doc, {...brand, address: "x"}).filter((c) => /read/.test(c.title)), [], `${role} ${hex}`)
    if (!["#000000", "#ffffff", "#808080"].includes(hex)) for (const v of [brand.dark[role], brand.darkFill[role]]) assert.ok(v === "#ffffff" || Math.abs(hue(v) - hue(hex)) < 0.12, `${role} ${hex} became ${v}`)
  }
})

test("in dark mode, words in a color of their own stay bright and a deep brand color stays as it is", () => {
  const brand = kitFrom(recolor("ink", "#29353c", PLAIN)); assert.ok(contrast(brand.dark.ink, brand.dark.paper) >= 12.9)
  assert.equal(recolor("primary", "#146dc7", brand).darkFill.primary, "#146dc7")
})

test("the logo is a picture when the kit has one, and the name when it doesn't or when asked", async () => {
  assert.match(await draw(branded(), "logo"), />Northlight</)
  const html = await draw(branded({logo: {...logo, dark: undefined}}), "logo", {href: "https://a.example"})
  assert.match(html, /<a href="https:\/\/a\.example"[^>]*><img src="https:\/\/a\.example\/day\.png" alt="Northlight" width="180"/)
  assert.equal(html.match(/<img/g).length, 1)
  assert.match(await draw(branded({logo}), "logo", {show: "name"}), />Northlight</)
})

test("a logo for dark backgrounds takes over in dark mode, and on a dark block", async () => {
  const html = await draw(branded({logo}), "logo")
  assert.match(html, /day\.png"[^>]*display:inline-block/); assert.match(html, /<!--\[if !mso\]><!-->\s*<img src="[^"]*night\.png"[^>]*display:none/)
  assert.match(html, /prefers-color-scheme:dark\)\{[^@]*\.lg-day\{display:none!important\}\.lg-night\{display:inline-block!important\}/)
  const deep = await draw(branded({logo}), "logo", {}, {bg: "primary"})
  assert.match(deep, /night\.png/); assert.doesNotMatch(deep, /day\.png/)
})

test("a logo that would vanish is pointed out", () => {
  const only = {...logo, dark: undefined}
  assert.deepEqual(said(branded({logo: only}), "logo").filter((t) => /logo/.test(t)), ["Your logo is hard to see in dark mode"])
  assert.deepEqual(said(branded({logo: only}), "logo", {}, {bg: "primary"}).filter((t) => /logo/.test(t)), ["Your logo is hard to see"])
  assert.deepEqual(said(branded({logo: {...only, tone: "light"}}), "logo").filter((t) => /logo/.test(t)), ["Your logo is hard to see"])
  for (const fine of [logo, {...only, tone: "mixed"}]) assert.deepEqual(said(branded({logo: fine}), "logo").filter((t) => /logo/.test(t)), [])
  assert.ok(said(branded({name: " "}), "logo").includes("Your logo block is empty"))
})

const two = (style, left = [make("text")], right = [make("text")]) => ({v: 1, blocks: [make("columns", {columns: [left, right]}, style)]})

test("a coupon is its code in a frame, with nothing to click, readable in the dark", async () => {
  const doc = block("coupon", {text: "BOWLS<20>"}), {html, errors} = await render(doc)
  assert.deepEqual([validate(doc), errors], [[], []])
  assert.match(html, /<p[^>]*>\s*BOWLS&lt;20&gt;\s*<\/p>/); assert.match(html, /border:2px dashed/); assert.ok(!html.includes("<a "))
  assert.ok(html.split("prefers-color-scheme:dark")[1].includes(`.btn.k-ink p{color:${roleHex(PLAIN, "ink", {dark: true})}!important}`))
  assert.match(wrong(block("coupon", {text: "x".repeat(31)})), /text/)
  const titles = (text) => check({meta: {subject: "Hi"}, ...block("coupon", {text})}, kit, "").map((c) => c.title)
  assert.ok(titles("").includes("The coupon has no code")); for (const same of ["YOURCODE", " yourcode "]) assert.ok(titles(same).includes("The coupon still has the sample code")); assert.ok(!titles("BOWLS20").some((t) => /coupon|Empty/.test(t)))
})

test("a label shows in capitals and keeps the words as written", async () => {
  const doc = block("text", {text: "<p>New this week</p>"}, {kind: "label"}), {html} = await render(doc)
  assert.match(html, /font-size:13px[^"]*text-transform:uppercase/); assert.ok(html.includes("New this week"))
  assert.match(wrong(block("text", {text: "<p>a</p>"}, {kind: "loud"})), /kind/)
  assert.ok(!(await render(block("text", {text: "<p>a</p>"}))).html.includes("uppercase"))
})

test("a narrow column is a fifth of the width, and three columns stay even", async () => {
  const widths = async (doc) => [...(await render(doc)).html.matchAll(/class="mj-column-per-([\d-]+)/g)].map((m) => m[1])
  assert.deepEqual(await widths(two({ratio: "narrow-left"})), ["20", "80"]); assert.deepEqual(await widths(two({ratio: "narrow-right"})), ["80", "20"])
  const three = {v: 1, blocks: [make("columns", {columns: [[make("text")], [make("text")], [make("text")]]}, {ratio: "narrow-left"})]}
  assert.equal(new Set(await widths(three)).size, 1)
})

test("a column's own background sets the words on it, in light and dark", async () => {
  const doc = two({bg2: "primary"}, [make("text", {text: "<p>left</p>"})], [make("text", {text: "<p>right</p>"}), make("button", {text: "Go", href: "https://a.example"})])
  const {html, errors} = await render(doc); assert.deepEqual([validate(doc), errors], [[], []])
  const color = (word) => html.slice(0, html.indexOf(`>${word}<`)).match(/.*[;"]color:(#\w+)/s)[1]
  assert.equal(color("left").toLowerCase(), roleHex(PLAIN, textOn(PLAIN, "paper")).toLowerCase()); assert.equal(color("right").toLowerCase(), roleHex(PLAIN, textOn(PLAIN, "primary")).toLowerCase())
  assert.match(html, /class="[^"]*\bcbg-primary\b/)
  assert.ok(html.split("prefers-color-scheme:dark")[1].includes(`.cbg-primary>table>tbody>tr>td>table{background:${roleHex(PLAIN, "primary", {dark: true, fill: true})}!important`))
  assert.match(wrong(two({bg1: "red"})), /bg1/)
})

test("contrast is checked against the column's own background", () => {
  const hard = (style) => check({meta: {subject: "Hi"}, ...two(style, [make("text", {text: "<p>a</p>"}, {color: "paper"})])}, kit, "").some((c) => c.title === "Hard to read")
  assert.ok(hard({})); assert.ok(!hard({bg1: "ink"})); assert.ok(hard({bg2: "ink"}))
})

test("a huge heading asks for a phone size", () => {
  const big = (mobile) => check({meta: {subject: "Hi"}, ...block("heading", {text: "Sale", level: 1}, {size: 120}, mobile)}, kit, "").some((c) => c.title === "This heading is too big for a phone")
  assert.ok(big()); assert.ok(big({size: 60})); assert.ok(!big({size: 44})); assert.ok(!big({hidden: true}))
  assert.match(wrong(block("heading", {text: "Sale", level: 1}, {size: 121})), /size/)
})

test("a heading as big as the brand's stops at 48 on phones, without a word", async () => {
  const large = {...kit, sizes: {...kit.sizes, h1: 72}}, h = (style, mobile, brand = large) => {
    const doc = {meta: {subject: "Hi"}, ...block("heading", {text: "Sale", level: 1}, style, mobile)}
    return [compile(doc, brand).match(/h3,[^{]*a,[^{]*\{font-size:(\d+)px/)?.[1], check(doc, brand, "").some((c) => c.title === "This heading is too big for a phone")]
  }
  assert.deepEqual(h(), ["48", false])
  assert.deepEqual(h({}, {align: "center"}), ["48", false])
  assert.deepEqual(h({}, {size: 40}), ["40", false])
  assert.deepEqual(h({}, {size: 60}), ["60", true])
  assert.deepEqual(h({size: 72}), [undefined, true])
  assert.deepEqual(h({}, undefined, kit), [undefined, false])
})

test("a button on a band in the main color has a shape of its own, by day and by night", () => {
  for (const primary of ["#e0b040", "#ffee00", "#1f2937", "#777777"]) {
    const brand = kitFrom(recolor("primary", primary, PLAIN))
    for (const bg of ["primary", primary]) for (const dark of [false, true]) {
      const {fill} = buttonOn(brand, bg, {})
      assert.ok(contrast(roleHex(brand, fill, {dark, fill: true}), roleHex(brand, bg, {dark, fill: true})) > 2, `${fill} on ${bg} ${primary} dark ${dark}`)
    }
  }
})

test("headings are light or bold, in the kit or in one email", async () => {
  const h = {...block("heading", {text: "Sale", level: 1}), theme: {headingWeight: 400}}
  assert.deepEqual(validate(h), []); assert.match((await render(h)).html, /<h1[^>]*font-weight:400/)
  for (const headingWeight of [500, "400", {}, null]) assert.match(wrong({...h, theme: {headingWeight}}), /400 or 700/)
})

test("a word that would break in the middle is pointed out, on a computer or a phone", async () => {
  const wide = (doc) => check({meta: {subject: "Hi"}, ...doc}, kit, "").map((c) => c.title).filter((t) => t.includes("too wide"))
  const big = (text, size = 44) => [make("heading", {text, level: 1}, {size})]
  assert.deepEqual(wide(two({ratio: "narrow-left"}, big("14"))), []); assert.deepEqual(wide(two({ratio: "narrow-left", bg1: "primary"}, big("$250", 56))), ["“$250” is too wide"])
  assert.deepEqual(wide(two({}, big("Workshop", 40))), []); assert.deepEqual(wide(two({stack: "keep"}, big("Workshop", 40))), ["“Workshop” is too wide on phones"])
  const code = (text, mobile) => wide(block("coupon", {text}, {}, mobile))
  assert.deepEqual([code("BOWLS20"), code("{{ coupon_code_of_this_person }}"), code("WELCOMESPRING2027XY"), code("WELCOMESPRING2027XY", {size: 14})], [[], [], ["“WELCOMESPRING2027XY” is too wide on phones"], []])
  assert.ok((await render(block("coupon", {text: "A"}, {}, {size: 14}))).html.match(/\.cpn\.m-\w+ p\{font-size:14px!important\}/))
})

test("words joined by a space that doesn't break count as one word", () => {
  const wide = (text) => check({meta: {subject: "Hi"}, ...block("heading", {text, level: 1}, {size: 80}, {size: 30})}, kit, "").map((c) => c.title).filter((t) => t.includes("too wide"))
  assert.deepEqual(wide("Come and pick something up"), [])
  for (const joined of ["&nbsp;", "\u00a0", "&#160;", "\u202f"]) assert.deepEqual(wide(`Come and pick something${joined}up`), ["“something up” is too wide"], joined)
})

test("a word is measured in the font Gmail shows, and in its weight", () => {
  const wide = (text, heading, headingWeight, size = 44) => check({meta: {subject: "Hi"}, ...block("heading", {text, level: 1}, {size}, {size: 20})}, {...kit, fonts: {...kit.fonts, heading}, headingWeight}, "").some((c) => c.title.includes("too wide"))
  // The place is 520 wide. The word is 7.1 times the size in Georgia, 8.4 in bold, and 7.7 in bold Helvetica.
  assert.deepEqual([wide("Congratulations", "Literata", 400, 65), wide("Congratulations", "Literata", 700, 65), wide("<strong>Congratulations</strong>", "Literata", 400, 65)], [false, true, true])
  assert.deepEqual([wide("Congratulations", "Georgia", 700, 65), wide("Congratulations", "Helvetica", 700, 65)], [true, false])
  assert.equal(wide("Congrátulátions", "Georgia", 400, 65), false)
  assert.equal(wide("Congratulations <strong>all</strong>", "Literata", 400, 65), false, "only the bold word is bold")
  assert.equal(wide("<strong>Hi</strong> Congratulations", "Literata", 400, 65), false)
  assert.equal(wide("</strong>Hi <strong>Congratulations</strong>", "Literata", 400, 65), true, "a stray closing tag doesn't undo the next bold")
  assert.equal(wide("새로운컬렉션출시새로운컬렉션출시", "Helvetica", 700, 65), false, "these break after any letter")
})
