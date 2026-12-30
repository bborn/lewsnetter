// What an agent may do to an email, and what it is told when it gets it wrong.
import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import {AGENT_OPS, edit, guide, restyle, start} from "../../app/javascript/email_blocks/agent.js"
import {History, InvalidEdit, apply, find, merge, validate} from "../../app/javascript/email_blocks/document.js"
import {undash} from "../../app/javascript/email_blocks/markup.js"
import {BLOCKS, make} from "../../app/javascript/email_blocks/registry.js"
import {PLAIN, contrast, recolor, textOn, roleHex} from "../../app/javascript/email_blocks/brand.js"

const shop = () => ({...JSON.parse(fs.readFileSync(new URL("../fixtures/files/email_blocks/shop.json", import.meta.url))), meta: {subject: "Bowls", preheader: ""}})
const ids = (doc) => doc.blocks.map((b) => b.id)
const run = (ops, doc = shop()) => edit(doc, ops, PLAIN).doc
const refusal = (work) => { try { work() } catch (e) { assert.ok(e instanceof InvalidEdit, String(e.stack)); return e.message } assert.fail("was allowed") }
const text = (id, words = "Hi") => ({id, type: "text", props: {text: `<p>${words}</p>`}})

test("inserts go above the links and footer that end the email, in order", () => {
  const doc = run([{op: "insert", block: text("one")}, {op: "insert", block: text("two")}]), order = ids(doc)
  assert.equal(order.indexOf("two"), order.indexOf("one") + 1)
  assert.ok(["social", "footer"].includes(doc.blocks[order.indexOf("two") + 1].type))
  assert.equal(doc.blocks.at(-1).type, "footer")
})

test("a block can go after another, into a column, or at an index", () => {
  const columns = {id: "pair", type: "columns", columns: [[text("left")], [text("right")]]}
  const doc = run([{op: "insert", index: 0, block: columns}, {op: "insert", after: "left", block: text("under")}, {op: "insert", into: {id: "pair", column: 1, index: 0}, block: text("over")}, {op: "move", id: "over", index: 0}])
  assert.deepEqual(ids(doc).slice(0, 2), ["over", "pair"])
  assert.deepEqual(find(doc, "pair").block.columns.map((c) => c.map((b) => b.id)), [["left", "under"], ["right"]])
})

test("em dashes come out of what a model wrote, and the sentence still reads", () => {
  for (const [was, now] of [
    ["The bowls — back Saturday", "The bowls, back Saturday"], ["a—b", "a, b"], ["Open 9—5", "Open 9–5"], ["<p>— Ruth</p>", "<p>Ruth</p>"], ["<p>Wait —</p>", "<p>Wait</p>"],
    ["Done. — Then", "Done. Then"], ["<b>Small</b> — $20", "<b>Small</b>, $20"], ["one &mdash; two", "one, two"], ["- a\n— b", "- a\nb"],
    ['{{ name | default: "—" }} — hi', '{{ name | default: "—" }}, hi'], ["Tuesdays 6–8, well-made", "Tuesdays 6–8, well-made"]
  ]) assert.equal(undash(was), now)
})

test("taking em dashes out leaves links alone and sees through bold and italics", () => {
  for (const [was, now] of [
    ['<p><a href="https://a.example/a—b">Read — more</a></p>', '<p><a href="https://a.example/a—b">Read, more</a></p>'],
    ["<p><em>— Ruth</em></p>", "<p><em>Ruth</em></p>"], ["<p><strong>Wait —</strong></p>", "<p><strong>Wait</strong></p>"],
    ["<p>Hi<br><em>— Ruth</em></p>", "<p>Hi<br><em>Ruth</em></p>"], ["Wait —— now", "Wait, now"], ["Wait — &mdash; now", "Wait, now"]
  ]) assert.equal(undash(was), now)
})

test("an edit writes none everywhere words go, when asked to, unless the email has some", () => {
  const ops = [{op: "meta", patch: {subject: "Blue — back"}}, {op: "insert", index: 0, block: {id: "row", type: "columns", columns: [[{id: "said", type: "quote", props: {text: "<p>Lovely — truly</p>", by: "Ada — Leeds"}}], [text("beside", "x")]]}}, {op: "insert", index: 0, block: {id: "pic", type: "image", props: {src: "https://a.example/a—b.png", alt: "A cup — blue"}}}]
  const doc = edit(shop(), ops, PLAIN, {plainly: true}).doc
  assert.equal(doc.meta.subject, "Blue, back"); assert.deepEqual([find(doc, "said").block.props.text, find(doc, "said").block.props.by], ["<p>Lovely, truly</p>", "Ada, Leeds"])
  assert.deepEqual([find(doc, "pic").block.props.alt, find(doc, "pic").block.props.src], ["A cup, blue", "https://a.example/a—b.png"])
  assert.equal(run(ops).meta.subject, "Blue — back")
  assert.equal(edit({...shop(), meta: {subject: "Mine — really", preheader: ""}}, ops, PLAIN, {plainly: true}).doc.meta.subject, "Blue — back")
})

test("one bad operation means none happen, and the message says which and why", () => {
  const doc = shop(), before = JSON.stringify(doc), first = ids(doc)[0]
  const say = refusal(() => edit(doc, [{op: "meta", patch: {subject: "New"}}, {op: "update", id: first, style: {padTop: 900}}], PLAIN))
  assert.match(say, /^ops\[1\] .*padTop: must be between 0 and 120px, got 900/)
  assert.equal(JSON.stringify(doc), before)
})

test("says what went wrong", () => {
  for (const [op, expected] of [
    [{op: "replace", doc: {}}, /ops\[0\]\.op: must be one of insert, update/],
    [{op: "update", id: "nope", props: {}}, /no block "nope"\. The blocks are /],
    [{op: "update", id: "footer1", text: "x"}, /update doesn't take text\. It takes id, props, style, mobile/],
    [{op: "insert", block: {type: "video"}}, /block\.type: must be one of logo, .*got "video"/],
    [{op: "insert", block: {type: "text", text: "Hi"}}, /block\.text: is not part of a block/],
    [{op: "insert", block: {type: "constructor"}}, /block\.type: must be one of/],
    [{op: "insert", block: {type: "columns"}}, /must be a list of 2 to 4 lists/],
    [{op: "insert", block: {type: "columns", columns: [[text("a1")]]}}, /needs 2 to 4 columns/],
    [{op: "insert", block: {type: "columns", columns: [[{type: "columns", columns: [[], []]}], []]}}, /block\.columns\[0\]\[0\]: columns cannot go inside columns/],
    [{op: "insert", block: text("x1"), after: "nope"}, /ops\[0\]\.after: no block "nope"/],
    [{op: "insert", block: text("x1"), after: "footer1", index: 0}, /takes one of after, into or index/],
    [{op: "insert", block: text("x1"), index: -1}, /must be a whole number/],
    [{op: "insert", block: text("x1"), into: {id: "footer1"}}, /needs the id of a columns block/],
    [{op: "meta", patch: {from: "x"}}, /takes subject and preheader/],
    [{op: "theme", patch: {padX: 3}}, /padX: is not a brand setting/],
    [{op: "theme", patch: {fonts: {heading: "Comic Sans"}}}, /must be one of Georgia/],
    [null, /ops\[0\]: must be an object/]
  ]) assert.match(refusal(() => run([op])), expected, JSON.stringify(op))
  assert.match(refusal(() => run([])), /at least one/)
  assert.match(refusal(() => run(Array(61).fill({op: "meta", patch: {}}))), /at most 60/)
})

test("the footer stays, but can move and be swapped for another", () => {
  const foot = shop().blocks.find((b) => b.type === "footer").id
  assert.match(refusal(() => run([{op: "remove", id: foot}])), /footer: must stay/)
  assert.equal(run([{op: "remove", id: foot}, {op: "insert", block: {id: "foot2", type: "footer"}}]).blocks.at(-1).id, "foot2")
})

test("text loses everything an email can't hold", () => {
  const {block} = find(run([{op: "insert", block: {id: "t1", type: "text", props: {text: "<p onclick=x>Hi <script>alert(1)</script><a href=\"javascript:x\">you</a></p>"}}}]), "t1")
  assert.doesNotMatch(block.props.text, /script|onclick/)
})

test("a new email gets a footer, and only one", () => {
  const doc = start([{type: "heading", props: {text: "News", level: 1}}])
  assert.deepEqual(doc.blocks.map((b) => b.type), ["heading", "footer"]); assert.deepEqual(validate(doc), [])
  assert.equal(start([text("t1"), {type: "footer"}]).blocks.length, 2)
  assert.match(refusal(() => start([{type: "heading", props: {level: 9}}])), /level: must be one of 1, 2, 3/)
})

test("a color brings its dark-mode values, the same as in the brand panel", () => {
  assert.deepEqual(restyle({colors: {primary: "#7c2d12"}, sizes: {h1: 40}}, PLAIN), {sizes: {h1: 40}, ...recolor("primary", "#7c2d12", PLAIN)})
  assert.deepEqual([restyle({headingWeight: 400}, PLAIN), restyle({headingWeight: null}, PLAIN)], [{headingWeight: 400}, {headingWeight: null}]); assert.match(refusal(() => restyle({headingWeight: 500}, PLAIN)), /400 or 700/)
  const look = restyle({colors: {accent: "#2a9d8f", ink: "#102030", primary: "#b45309"}}, PLAIN), brand = merge(PLAIN, look)
  for (const fill of ["primary", "accent", "paper"]) assert.ok(contrast(roleHex(brand, textOn(brand, fill)), roleHex(brand, fill)) >= 4.5, fill)
  const back = merge(look, restyle({colors: {primary: null}}, brand))
  assert.equal(back.colors.primary, undefined); assert.equal(back.dark.primary, undefined); assert.equal(back.darkFill.primary, undefined)
})

test("the guide covers every block type and every setting", () => {
  const {blocks, every_block} = guide(Object.keys(BLOCKS), PLAIN)
  assert.ok(every_block.style.bg)
  for (const [type, d] of Object.entries(BLOCKS)) {
    assert.ok(blocks[type].use, type)
    assert.deepEqual([Object.keys(blocks[type].props), Object.keys(blocks[type].style)], [Object.keys(d.content), Object.keys(d.style)])
  }
  assert.match(refusal(() => guide(["video"], PLAIN)), /no block type video/)
  assert.equal(AGENT_OPS.length, 6)
})

test("an email has one footer, always last, whoever is editing", () => {
  const doc = shop(), foot = doc.blocks.at(-1).id, first = doc.blocks[0].id, cols = make("columns", {columns: [[], []]})
  const refused = (ops, words) => { assert.throws(() => apply(doc, ops), (e) => words.test(e.errors[0].message)); }
  refused([{op: "insert", block: make("footer"), to: {}}], /one footer/)
  refused([{op: "move", id: foot, to: {index: 0}}], /always comes last/)
  refused([{op: "move", id: first, to: {after: foot}}], /always comes last/)
  refused([{op: "insert", block: cols, to: {index: 0}}, {op: "move", id: foot, to: {parent: cols.id, column: 0}}], /outside any columns/)
  assert.throws(() => edit(doc, [{op: "insert", block: {type: "footer"}}]), /one footer/)
  assert.throws(() => start([{type: "footer"}, {type: "text", props: {text: "<p>Hi</p>"}}]), /always comes last/)
  assert.deepEqual(validate(apply(doc, [{op: "remove", id: foot}])), [], "without one it can be saved, not sent")
})

test("undoing a run that swapped the footer puts the old one back at the end", () => {
  const h = new History(shop()), old = h.doc.blocks.at(-1).id, run = {by: "agent", run: "r"}
  h.commit([{op: "remove", id: old}, {op: "insert", block: make("footer"), to: {}}], run)
  h.commit([{op: "insert", block: make("text", {text: "<p>Mine</p>"}), to: {index: h.doc.blocks.length - 1}}])
  assert.deepEqual(h.undoRun("r").kept, []); assert.equal(h.doc.blocks.at(-1).id, old); assert.match(JSON.stringify(h.doc), /Mine/)
})

test("an edit says which of the person's words it took out, and stays quiet about small fixes", () => {
  const doc = start([
    {id: "intro", type: "text", props: {text: "<p>We runs  a throwing class on Tuesdays at 6, eight places, $45.</p>"}},
    {id: "bye", type: "text", props: {text: "<p>See you Saturday,, bring a friend and an apron if you like</p><p>Ruth and Eli</p>"}}
  ])
  const after = (...ops) => edit(doc, ops).removed
  const say = (id, text) => ({op: "update", id, props: {text}})
  assert.deepEqual(after(say("intro", "<p>We run a throwing class on Tuesdays at 6, eight places, $45.</p>")), [])
  assert.deepEqual(after(say("bye", "<p>See you Saturday,</p><p>Ruth and Eli</p>")), ["bring a friend and an apron if you like"])
  assert.deepEqual(after(say("intro", "<p>We run a throwing class on Tuesdays at 6, eight places.</p>")), ["$45."])
  assert.deepEqual(after({op: "remove", id: "bye"}), ["See you Saturday,,", "bring a friend and an apron if you like", "Ruth and Eli"])
  assert.deepEqual(after({op: "remove", id: "bye"}, {op: "insert", index: 0, block: {type: "text", props: {text: "<p>See you Saturday, bring a friend and an apron if you like.</p><p>Ruth and Eli</p>"}}}), [], "moved, not removed")
  assert.equal(after(say("intro", `<p>${"x"}</p>`), {op: "meta", patch: {subject: "Hi"}}).length > 0, true)
})

test("a sentence that lost its not is always listed, wherever else the email says not", () => {
  const doc = start([
    {id: "aa", type: "text", props: {text: "<p>We do not ship glazed bowls on Mondays. The studio isn’t open to dogs, sorry.</p><p>No refunds.</p>"}},
    {id: "bb", type: "text", props: {text: "<p>It's not a class, and there is no exam.</p>"}}
  ])
  const after = (text) => edit(doc, [{op: "update", id: "aa", props: {text}}]).removed
  assert.deepEqual(after("<p>We do ship glazed bowls on Mondays. The studio isn’t open to dogs, sorry.</p><p>No refunds.</p>"), ["We do not ship glazed bowls on Mondays."])
  assert.deepEqual(after("<p>We do not ship glazed bowls on Mondays. The studio is open to dogs, sorry.</p><p>No refunds.</p>"), ["The studio isn’t open to dogs,"])
  assert.deepEqual(after("<p>We do not ship glazed bowls on Mondays. The studio isn’t open to dogs, sorry.</p><p>Refunds.</p>"), ["No refunds."])
  assert.deepEqual(after("<p>We don’t ship glazed bowls on Mondays. The studio is not open to dogs, sorry.</p><p>No refunds.</p>"), [], "said another way")
  assert.deepEqual(edit(start([{id: "aa", type: "button", props: {text: "Not now", href: ""}}]), [{op: "update", id: "aa", props: {text: "Now"}}]).removed, ["Not now"])
  assert.deepEqual(edit(start([{id: "aa", type: "text", props: {text: "<p>No, not yet.</p><p>Not now, not ever.</p>"}}]), [{op: "update", id: "aa", props: {text: "<p>Not now, not ever.</p>"}}]).removed, ["No,", "not yet."])
})

test("undoing a run keeps a block it had moved into new columns", () => {
  const h = new History(shop()), moved = h.doc.blocks.find((b) => b.type === "text").id, cols = make("columns", {columns: [[], []]})
  h.commit([{op: "insert", block: cols, to: {index: 0}}, {op: "move", id: moved, to: {parent: cols.id, column: 0}}], {by: "agent", run: "r"})
  h.commit([{op: "meta", patch: {subject: "Mine"}}])
  assert.deepEqual(h.undoRun("r").kept, []); assert.ok(find(h.doc, moved)); assert.equal(find(h.doc, cols.id), null)
})
