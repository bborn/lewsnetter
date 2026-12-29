// The editor's saving, without a browser or a server.
import test from "node:test"
import assert from "node:assert/strict"
import {Autosave} from "../../app/javascript/email_editor/autosave.js"

const answer = (status, body, more = {}) => ({ok: status < 300, status, json: async () => { if (!body) throw new Error("no JSON"); return body }, ...more})

function setup(...replies) {
  const sent = [], seen = [], page = {text: "a"}
  const save = new Autosave({
    url: "/save", token: "t1", revision: "r0", content: () => ({...page}), onStatus: (status, detail) => seen.push({status, ...detail}),
    reloadToken: async () => "t2",
    fetch: async (_, {body, headers}) => { sent.push({...JSON.parse(body), token: headers["X-CSRF-Token"]}); const next = replies.shift() ?? answer(200, {revision: `r${sent.length}`}); return typeof next === "function" ? next() : next }
  })
  const type = (text) => { page.text = text; save.change() }
  return {save, sent, seen, type, last: () => seen.at(-1)}
}

test("a burst of typing is one save, with the version it started from", async (t) => {
  t.mock.timers.enable({apis: ["setTimeout", "Date"]})
  const {save, sent, type} = setup()
  type("ab"); t.mock.timers.tick(400); type("abc"); t.mock.timers.tick(799)
  assert.equal(sent.length, 0)
  t.mock.timers.tick(1); await save.busy
  assert.deepEqual(sent, [{revision: "r0", text: "abc", token: "t1"}])
  assert.equal(save.pending, false); assert.equal(save.revision, "r1")
})

test("someone who never pauses is still saved every five seconds", (t) => {
  t.mock.timers.enable({apis: ["setTimeout", "Date"], now: 1000})
  const {sent, type} = setup()
  for (let i = 0; i < 11; i++) { type(`word ${i}`); t.mock.timers.tick(500) }
  assert.equal(sent.length, 1)
})

test("what is typed during a save goes in the next one, with the new version", async () => {
  let release; const slow = new Promise((r) => { release = r })
  const {save, sent, type} = setup(() => slow)
  type("one"); const done = save.flush(); type("two"); release(answer(200, {revision: "r1"}))
  assert.equal(await done, true)
  assert.deepEqual(sent.map((s) => [s.revision, s.text]), [["r0", "one"], ["r1", "two"]])
  clearTimeout(save.timer)
})

test("a newer email elsewhere stops saving until the person chooses", async () => {
  const {save, sent, type, last} = setup(answer(409, {email: {revision: "r9"}, by: "Ruth", editable: true}))
  type("mine"); assert.equal(await save.flush(), false)
  assert.deepEqual(last(), {status: "conflict", email: {revision: "r9"}, by: "Ruth"})
  type("more"); assert.equal(await save.flush(), false); assert.equal(sent.length, 1); assert.equal(save.pending, true)
  assert.equal(await save.resolve("r9"), true)
  assert.deepEqual([sent[1].revision, sent[1].text], ["r9", "more"])
})

test("nothing more is sent once the campaign is going out", async () => {
  for (const reply of [answer(409, {email: {}, editable: false}), answer(422, {errors: ["can't change"], locked: true})]) {
    const {save, sent, type, last} = setup(reply)
    type("late"); await save.flush(); type("later"); await save.flush()
    assert.equal(last().status, "locked"); assert.equal(sent.length, 1)
  }
})

test("a refused save says why and tries again after the next change", async () => {
  const {save, type, last} = setup(answer(422, {errors: ["heading b1: no"]}))
  type("{%"); assert.equal(await save.flush(), false)
  assert.deepEqual(last(), {status: "refused", errors: ["heading b1: no"]}); assert.equal(save.pending, true)
  type("ok"); assert.equal(await save.flush(), true); assert.equal(last().status, "saved")
})

test("without a connection it keeps trying, and nothing is lost", async (t) => {
  t.mock.timers.enable({apis: ["setTimeout", "Date"]})
  const down = () => { throw new TypeError("offline") }
  const {save, sent, type, last} = setup(down, answer(502, null), undefined)
  type("kept"); await save.flush(); assert.equal(last().status, "offline"); assert.equal(save.pending, true)
  t.mock.timers.tick(2000); await save.busy; assert.equal(last().status, "offline")
  t.mock.timers.tick(5000); await save.busy; assert.equal(last().status, "saved")
  assert.equal(sent.at(-1).text, "kept")
})

test("an old page token is replaced once, and signing out is said", async (t) => {
  const again = setup(answer(422, null)); again.type("x"); assert.equal(await again.save.flush(), true)
  assert.deepEqual(again.sent.map((s) => s.token), ["t1", "t2"])
  const out = setup(answer(401, {error: "Sign in"}), answer(401, {error: "Sign in"})); out.type("x"); await out.save.flush()
  assert.equal(out.last().status, "signed-out"); assert.equal(out.sent.length, 2)
  clearTimeout(out.save.timer)
})
