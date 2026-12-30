import test from "node:test"
import assert from "node:assert/strict"
import {inOrder} from "../../app/javascript/chat_events.js"

test("events that overtook each other are put back in order, and a lost one holds nothing up for long", (t) => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const got = [], take = inOrder((e) => got.push(`${e.turn || ""}${e.n ?? "-"}`)), send = (turn, ...ns) => ns.forEach((n) => take({turn, n}))
  send("a", 2, 0, 1); take({type: "full"}); assert.deepEqual(got.splice(0), ["a0", "a1", "a2", "-"])
  send("a", 4, 6, 5); assert.deepEqual(got.splice(0), []); t.mock.timers.tick(1000); assert.deepEqual(got.splice(0), ["a4", "a5", "a6"])
  send("a", 9, 8); send("b", 0); assert.deepEqual(got.splice(0), ["a8", "a9", "b0"])
  send("a", 7); send("b", 1); assert.deepEqual(got, ["a7", "b1"])
})

test("a lost event holds a reply that keeps streaming up for one second, not until it stops", (t) => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const got = [], take = inOrder((e) => got.push(e.n))
  take({turn: "a", n: 0})
  for (let n = 2; n <= 6; n++) { take({turn: "a", n}); t.mock.timers.tick(250) }
  assert.deepEqual(got, [0, 2, 3, 4, 5, 6])
})

test("a second run of the same turn counts from 0, and what the first one still sends is left out", () => {
  const got = [], take = inOrder((e) => got.push(`${e.run}.${e.n}`)), send = (run, ...ns) => ns.forEach((n) => take({turn: "a", run, n}))
  send(1, 0, 1); send(2, 1, 0); send(1, 2, 3); send(2, 2)
  assert.deepEqual(got, ["1.0", "1.1", "2.0", "2.1", "2.2"])
})
