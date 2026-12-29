// Run by test/javascript_test.rb, or: node --test "test/javascript/*.test.mjs"
import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import {escapeHtml} from "../../app/javascript/html_escape.js"

test("escapes quotes, angle brackets, ampersands and backticks", () => {
  assert.equal(escapeHtml(`" onfocus="x' <b>&\``), "&quot; onfocus=&quot;x&#39; &lt;b&gt;&amp;&#96;")
})

test("nullish becomes empty and other values are stringified", () => {
  assert.equal(escapeHtml(null), "")
  assert.equal(escapeHtml(undefined), "")
  assert.equal(escapeHtml(0), "0")
})

test("a rule value cannot break out of a double or single quoted attribute", () => {
  const evil = `" autofocus onfocus="alert(1)`
  const dq = `<input value="${escapeHtml(evil)}">`
  const sq = `<input value='${escapeHtml(`' onfocus='x`)}'>`
  assert.equal((dq.match(/"/g) || []).length, 2)
  assert.equal((sq.match(/'/g) || []).length, 2)
  assert.ok(!dq.includes("onfocus=\""))
})

test("segments builder runs every interpolated value through escape()", () => {
  const src = fs.readFileSync(new URL("../../app/javascript/controllers/segments_builder_controller.js", import.meta.url), "utf8")
  // Rule values, field keys and option values inside attributes must be escaped.
  for (const raw of ['value="${rule.', 'value="${v}', 'value="${f.key}', 'value="${o}', "param='${"]) {
    assert.ok(!src.includes(raw), `unescaped interpolation: ${raw}`)
  }
  assert.match(src, /escape\(s\) \{\s*return escapeHtml\(s\)/)
})
