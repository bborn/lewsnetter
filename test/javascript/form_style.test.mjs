// How a sign-up form takes the look of a brand kit.
import {test} from "node:test"
import assert from "node:assert/strict"
import {PLAIN, contrast, formStyle} from "../../app/javascript/email_blocks/brand.js"

const kit = (colors) => ({...PLAIN, colors: {...PLAIN.colors, ...colors}})

test("everything on a form can be read, whatever colors the brand has", () => {
  let seed = 7
  const hex = () => "#" + [0, 0, 0].map(() => (seed = (seed * 1103515245 + 12345) % 2147483648, seed % 256).toString(16).padStart(2, "0")).join("")
  const kits = Array.from({length: 500}, () => kit(Object.fromEntries(Object.keys(PLAIN.colors).map((role) => [role, hex()]))))
  for (const brand of [PLAIN, kit({primary: "#ffee00"}), kit({paper: "#111827", canvas: "#000000", ink: "#f9fafb"}), kit({paper: "#777777"}), ...kits]) {
    const s = formStyle(brand)
    for (const [text, on] of [["ink", "paper"], ["quiet", "paper"], ["link", "paper"], ["problem", "paper"], ["on_primary", "primary"], ["name", "canvas"], ["canvas_quiet", "canvas"]])
      assert.ok(contrast(s[text], s[on]) >= 4.5, `${text} ${s[text]} on ${on} ${s[on]} in ${JSON.stringify(brand.colors)}`)
    assert.ok(contrast(s.field, s.paper) >= 3, JSON.stringify(brand.colors))
  }
})

test("a brand's own colors, fonts and button are used when they can be read", () => {
  const s = formStyle({...kit({primary: "#2f5d46", paper: "#fffdf7"}), fonts: {heading: "Georgia", body: "Courier New"}, button: {...PLAIN.button, radius: 80}})
  assert.deepEqual([s.primary, s.on_primary, s.paper, s.radius, s.field_radius], ["#2f5d46", "#ffffff", "#fffdf7", "24px", "10px"])
  assert.equal(s.heading_font, "Georgia, 'Times New Roman', serif")
  assert.equal(s.body_font, "'Courier New', Courier, monospace")
})
