// An agent and a person in the same email, and the conversation in the panel.
import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {apply, carry, find, validate} from "../../app/javascript/email_blocks/document.js"
import {make} from "../../app/javascript/email_blocks/registry.js"
import {Autosave} from "../../app/javascript/email_editor/autosave.js"
import {reduce} from "../../app/javascript/email_editor/agent.js"
import {ideas} from "../../app/javascript/email_editor/ideas.js"

const shop = () => ({...JSON.parse(readFileSync(new URL("../fixtures/files/email_blocks/shop.json", import.meta.url))), meta: {subject: "Bowls", preheader: ""}})
const text = (doc, id) => find(doc, id)?.block.props.text
const ids = (doc) => doc.blocks.map((b) => b.id)

test("changes to different blocks both stay", () => {
  const from = shop(), [a, b] = from.blocks.filter((x) => x.type === "heading" || x.type === "text").map((x) => x.id), extra = make("divider")
  const agent = apply(from, [{op: "update", id: a, props: {text: "Agent"}}, {op: "insert", block: extra, to: {after: a}}, {op: "meta", patch: {subject: "New"}}, {op: "theme", patch: {colors: {primary: "#112233"}}}])
  const person = apply(from, [{op: "update", id: b, props: {text: "<p>Mine</p>"}}, {op: "theme", patch: {colors: {accent: "#445566"}}}, {op: "meta", patch: {preheader: "Hello"}}])
  const {doc, kept} = carry(from, agent, person)
  assert.deepEqual(kept, []); assert.equal(text(doc, a), "Agent"); assert.equal(text(doc, b), "<p>Mine</p>")
  assert.equal(ids(doc)[ids(doc).indexOf(a) + 1], extra.id)
  assert.deepEqual(doc.meta, {subject: "New", preheader: "Hello"}); assert.deepEqual(doc.theme.colors, {...from.theme?.colors, primary: "#112233", accent: "#445566"})
  assert.deepEqual(validate(doc), [])
})

test("where both changed the same thing, the one who is here keeps theirs, and it is named", () => {
  const from = shop(), id = from.blocks.find((b) => b.type === "heading").id, set = (words, subject, color) => apply(from, [{op: "update", id, props: {text: words}}, {op: "meta", patch: {subject}}, {op: "theme", patch: {colors: {primary: color}}}])
  const mine = set("Mine", "Mine", "#111111"), {doc, kept} = carry(from, set("Agent", "Agent", "#222222"), mine)
  assert.deepEqual(kept, [id, "look", "subject"]); assert.deepEqual(doc, mine)
  assert.deepEqual(carry(from, mine, structuredClone(mine)).kept, [], "the same change twice is no clash")
})

test("a block the person deleted stays deleted, and one they are writing in isn't taken away", () => {
  const from = shop(), [a, b] = ids(from).slice(1, 3)
  const {doc} = carry(from, apply(from, [{op: "move", id: a, to: {index: 4}}]), apply(from, [{op: "remove", id: a}])); assert.equal(find(doc, a), null)
  const target = from.blocks.find((x) => x.type === "text").id, mine = apply(from, [{op: "update", id: target, props: {text: "<p>Writing</p>"}}])
  const out = carry(from, apply(from, [{op: "remove", id: target}, ...(b === target ? [] : [{op: "remove", id: b}])]), mine)
  assert.equal(text(out.doc, target), "<p>Writing</p>"); assert.deepEqual(out.kept, [target])
})

test("the order of keys is no change", () => {
  const from = shop(), {meta, blocks, ...rest} = from
  assert.equal(carry(from, {meta, blocks, ...rest}, from).changes, 0)
})

// Two hundred random pairs: whatever comes out keeps to the rules, and nothing the person did is lost.
test("merging never breaks the email or loses the person's words", () => {
  let seed = 7; const rand = (n) => (seed = seed * 16807 % 2147483647) % n
  const change = (doc, name) => { for (let i = 0; i < 4; i++) {
    const all = doc.blocks.filter((b) => b.type !== "footer"), b = all[rand(all.length)], op = [
      {op: "move", id: b.id, to: {index: rand(all.length)}}, {op: "insert", block: make("text", {text: `<p>${name}${i}</p>`}), to: {index: rand(all.length)}},
      {op: "insert", block: make("columns", {columns: [[make("text", {text: `<p>${name} in ${i}</p>`})], []]}), to: {index: rand(all.length)}}, ...(name === "agent" ? [{op: "remove", id: b.id}] : [{op: "update", id: b.id, style: {padTop: rand(40)}}])][rand(4)]
    doc = apply(doc, [op])
  } return doc }
  for (let i = 0; i < 200; i++) {
    const from = shop(), mine = change(from, "mine"), {doc} = carry(from, change(from, "agent"), mine)
    assert.deepEqual(validate(doc), [])
    for (const words of JSON.stringify(mine).match(/<p>mine[^<]*/g) || []) assert.ok(JSON.stringify(doc).includes(words), words)
    const all = JSON.stringify(doc).match(/"id":"\w+"/g); assert.equal(new Set(all).size, all.length)
  }
})

const answer = (status, body) => ({ok: status < 300, status, json: async () => body})
function saver(replies, takeIn) {
  const page = {text: "a"}, sent = [], seen = []
  const save = new Autosave({url: "/save", token: "t", revision: "r0", content: () => ({...page}), onStatus: (s) => seen.push(s), takeIn: (body) => takeIn(save, page, body),
    fetch: async (_, {body}) => { sent.push(JSON.parse(body)); return replies.shift() ?? answer(200, {revision: `r${sent.length}`}) }})
  return {save, sent, seen, page}
}

test("a save that meets an agent's version takes it in and saves both, with no question", async () => {
  const {save, sent, seen, page} = saver([answer(409, {email: {revision: "r9", text: "agent"}, agent: true, editable: true})], (save, page, {email}) => { page.text += "+agent"; save.adopt(email, true); return true })
  page.text = "mine"; save.change(); assert.equal(await save.flush(), true)
  assert.deepEqual(sent.map((s) => [s.revision, s.text]), [["r0", "mine"], ["r9", "mine+agent"]])
  assert.ok(!seen.includes("conflict")); assert.deepEqual(save.base, {text: "mine+agent"}); assert.equal(save.pending, false)
})

test("nothing is saved while a newer version is being fetched", async () => {
  const {save, sent, page} = saver([], () => true)
  let release; const fetched = new Promise((r) => { release = r })
  const taking = save.alone(async () => { await fetched; page.text += "+agent"; save.adopt({revision: "r5", text: "agent"}, true) })
  page.text = "mine"; save.change(); const saving = save.flush(); await null; assert.equal(sent.length, 0)
  release(); await taking; assert.equal(await saving, true); clearTimeout(save.timer)
  assert.deepEqual(sent.map((s) => [s.revision, s.text]), [["r5", "mine+agent"]])
})

test("a turn, as it arrives", () => {
  const events = [
    {type: "message_full", role: "user", message_id: 1, content: "Shorter"}, {type: "turn_start", turn: "t"},
    {type: "message_start", message_id: 9}, {type: "chunk", message_id: 9, content_delta: "I'll shorten it"}, {type: "message_end", message_id: 9, content: "I'll shorten it", aside: true},
    {type: "tool_call", tool_call_id: "a", name: "emails_edit", arguments: {label: "Shortened it"}}, {type: "tool_result", ok: false},
    {type: "tool_call", tool_call_id: "b", name: "emails_edit", arguments: {label: "Shortened the intro"}}, {type: "tool_result", ok: true},
    {type: "message_start", message_id: 2}, {type: "chunk", message_id: 2, content_delta: "Do"}, {type: "chunk", message_id: 2, content_delta: "ne"}, {type: "message_end", message_id: 2, content: "Done."},
    {type: "something new"}, {type: "turn_end", turn: "t", stopped: false}
  ]
  const {items, status, asked} = events.reduce(reduce, {status: "working", asked: "Shorter", items: []})
  assert.deepEqual([status, asked], ["idle", null])
  assert.deepEqual(items.map((i) => [i.who, i.text || i.label || i.id]), [["you", "Shorter"], ["step", "Shortened the intro"], ["agent", "Done."], ["turn", "t"]])
  assert.ok(items.every((i) => !i.busy))
})

test("a question goes away once it is answered, here or in another tab", () => {
  const asked = reduce({status: "working", items: []}, {type: "approval_request", tool_call_id: "x", summary: "Change the brand's colors"})
  assert.equal(asked.items[0].text, "Change the brand's colors"); assert.deepEqual(reduce(asked, {type: "approval_decided", tool_call_id: "x"}).items, [])
})

test("an agent's new footer replaces the old one, below what the person added", () => {
  const from = shop(), old = from.blocks.at(-1).id, next = make("footer")
  const agent = apply(from, [{op: "remove", id: old}, {op: "insert", block: next, to: {}}]), mine = apply(from, [{op: "insert", block: make("text", {text: "<p>Mine</p>"}), to: {index: from.blocks.length - 1}}])
  const {doc, kept} = carry(from, agent, mine)
  assert.deepEqual(kept, []); assert.equal(doc.blocks.at(-1).id, next.id); assert.equal(find(doc, old), null); assert.match(JSON.stringify(doc), /Mine/)
})

test("an empty conversation offers three things that fit this email", () => {
  const doc = shop(), all = (d, issues) => ideas(d, issues).map((i) => i.text)
  assert.equal(all(doc).length, 3); assert.equal(all(doc)[0], "Write the preview text")
  assert.deepEqual(all(doc, [{title: "Image has no alt text"}, {title: "Image has no alt text"}, {title: "first_name has no fallback"}]), ["Write the preview text", "Describe the 2 pictures without alt text", "Add a fallback where a detail can be missing"])
  const done = {...doc, meta: {subject: "Bowls", preheader: "On Saturday"}}
  assert.ok(!all(done).includes("Write the preview text")); assert.equal(all(done).length, 3)
  const empty = {blocks: [make("heading", {text: "Say the main thing here", level: 1})], meta: {}}
  assert.ok(ideas(empty).every((i) => i.start && i.text)); assert.equal(ideas({blocks: [], meta: {}}).length, 3)
})

test("what is left of the AI comes with the end of a turn, and goes when there is nothing to say", () => {
  const low = {state: "low", message: "About 20 AI requests left this month. More on January 1.", more: null}
  let agent = {items: [], status: "working", allowance: null}
  agent = reduce(agent, {type: "turn_end", turn: "a", allowance: low}); assert.deepEqual(agent.allowance, low)
  assert.equal(reduce(agent, {type: "turn_end", turn: "b"}).allowance, null)
  assert.equal(reduce(agent, {type: "allowance", allowance: {...low, state: "out"}}).allowance.state, "out")
})

test("a reply that was cut off goes on without its half sentence and its unfinished step", () => {
  const before = [
    {type: "message_full", message_id: 1, role: "user", content: "Shorter"}, {type: "turn_start", turn: "1"},
    {type: "tool_call", tool_call_id: "a", name: "emails_edit", arguments: {label: "Shortened it"}}, {type: "tool_result", ok: true},
    {type: "tool_call", tool_call_id: "b", name: "emails_edit", arguments: {label: "Something else"}},
    {type: "message_start", message_id: 2}, {type: "chunk", message_id: 2, content_delta: "I have sho"}
  ].reduce(reduce, {status: "working", items: []})
  const {items, status} = reduce(before, {type: "turn_start", turn: "1", again: true})
  assert.deepEqual(items.map((i) => i.text || i.label), ["Shorter", "Shortened it"]); assert.equal(status, "working")
  assert.equal(reduce(before, {type: "turn_start", turn: "1"}).items.length, before.items.length)
})

test("a message that couldn't be passed on goes, and a reply nobody has started says so until it starts", () => {
  let agent = reduce({status: "working", items: []}, {type: "message_full", message_id: 1, role: "user", content: "Shorter"})
  agent = reduce(agent, {type: "waiting", message: "Not started yet"}); assert.equal(agent.problem, "Not started yet"); assert.equal(agent.status, "working")
  assert.equal(reduce(agent, {type: "turn_end", turn: "x", stopped: true}).problem, null)
  assert.equal(reduce(agent, {type: "turn_start", turn: "1"}).problem, null)
  assert.deepEqual(reduce(agent, {type: "message_gone", message_id: 1}).items, [])
})
