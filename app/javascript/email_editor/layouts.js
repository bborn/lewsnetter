// Ready-made groups of blocks, in the brand's own colors and type. Their
// pictures start empty, and the checks stop a send until each has one.
import {make} from "../email_blocks/registry.js"

const p = (...lines) => lines.map((l) => `<p>${l}</p>`).join("")
const product = (name) => [
  make("image", {src: "", alt: ""}),
  make("text", {text: p(`<strong>${name}</strong><br>$00`)}, {size: 15, lineHeight: 1.45})
]

export const LAYOUTS = [
  {id: "opener", label: "Photo opener", make: () => [
    make("image", {src: "", alt: ""}, {bleed: true, padTop: 0, padBottom: 0}),
    make("heading", {text: "Say the main thing here", level: 1}, {align: "center", padTop: 36}),
    make("text", {text: p("Two or three sentences on why this matters today.")}, {align: "center"}),
    make("button", {text: "Read more", href: ""}, {align: "center", padBottom: 36})]},
  {id: "side", label: "Photo and words", make: () => [
    make("columns", {columns: [
      [make("image", {src: "", alt: ""})],
      [make("heading", {text: "A smaller story", level: 3}), make("text", {text: p("A few lines beside a photo. On phones the photo goes on top.")}), make("button", {text: "Read it", href: ""}, {variant: "outline"})]
    ]}, {valign: "middle", padTop: 32, padBottom: 32})]},
  {id: "three", label: "Three products", make: () => [
    make("columns", {columns: [product("First one"), product("Second one"), product("Third one")]}, {gap: 16})]},
  {id: "event", label: "Event details", make: () => [
    make("heading", {text: "Name of the event", level: 2}, {bg: "accent", padTop: 36}),
    make("columns", {columns: [
      [make("text", {text: p("<strong>When</strong><br>Day and date<br>Start to finish")})],
      [make("text", {text: p("<strong>Where</strong><br>Street address<br>Which door")})]]}, {bg: "accent", padTop: 4, padBottom: 8}),
    make("button", {text: "Save a spot", href: ""}, {bg: "accent", fill: "ink", padBottom: 36})]},
  {id: "quote", label: "Customer quote", make: () => [
    make("quote", {text: p("Something a customer said, in their own words."), by: "Their name"}, {bg: "primary", padTop: 48, padBottom: 48})]},
  {id: "signoff", label: "Sign-off", make: () => [
    make("text", {text: p("Thanks for reading,", "Your name")}, {padTop: 32})]}
]
