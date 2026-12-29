// Gets a logo ready for email: a PNG inboxes show, with the empty space around
// it cut off so the width you set is the width you see, and a note of whether
// it is dark or light itself.
import {contrast} from "../email_blocks/brand.js"

// The widest a logo can be in an email, on a sharp screen.
const WIDEST = 800, NEEDS = 2

const open = (file) => new Promise((done, fail) => {
  const url = URL.createObjectURL(file), image = new Image()
  image.onload = () => { URL.revokeObjectURL(url); done(image) }
  image.onerror = () => { URL.revokeObjectURL(url); fail(new Error("This browser can’t read that picture. Try a PNG, JPG or SVG.")) }
  image.src = url
})
const sheet = (width, height) => {
  const canvas = Object.assign(document.createElement("canvas"), {width: Math.max(1, Math.round(width)), height: Math.max(1, Math.round(height))})
  return [canvas, canvas.getContext("2d", {willReadFrequently: true})]
}
const png = (canvas, name) => new Promise((done, fail) => canvas.toBlob((blob) => blob ? done(new File([blob], `${name}.png`, {type: "image/png"})) : fail(new Error("That picture is too large for this browser to resize."))))

// What is left after cutting off empty edges, or null for an empty picture.
export function box({data, width, height}) {
  let [left, top, right, bottom] = [width, height, -1, -1]
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) if (data[(y * width + x) * 4 + 3] > 8) { left = Math.min(left, x); right = Math.max(right, x); top = Math.min(top, y); bottom = y }
  return right < 0 ? null : {left, top, width: right - left + 1, height: bottom - top + 1}
}

// "dark" when most of it can't be seen on dark paper, "light" when most can't
// be seen on white.
export function toneOf({data}, brand) {
  let seen = 0, dark = 0, light = 0
  const step = Math.max(1, Math.floor(data.length / 4 / 20000)) * 4
  for (let i = 0; i < data.length; i += step) {
    if (data[i + 3] < 128) continue
    const hex = "#" + [data[i], data[i + 1], data[i + 2]].map((v) => v.toString(16).padStart(2, "0")).join(""); seen++
    if (contrast(hex, brand.dark.paper) < NEEDS) dark++
    if (contrast(hex, brand.colors.paper) < NEEDS) light++
  }
  // With no see-through parts, whatever is on the background still shows.
  const most = seen * (seen * step > data.length * 0.97 ? 0.97 : 0.5)
  return dark > most ? "dark" : light > most ? "light" : "mixed"
}

// Returns {file, tone, width}: the width that suits it in an email.
export async function prepareLogo(file, brand) {
  if (!file.type.startsWith("image/")) throw new Error("That isn’t a picture.")
  const image = await open(file), svg = file.type === "image/svg+xml"
  // An SVG without a size of its own has none in some browsers.
  const wide = image.naturalWidth || 400, tall = image.naturalHeight || 200
  const scale = svg ? WIDEST / wide : Math.min(1, WIDEST / wide)
  const [canvas, ink] = sheet(wide * scale, tall * scale)
  ink.imageSmoothingQuality = "high"; ink.drawImage(image, 0, 0, canvas.width, canvas.height)
  const cut = box(ink.getImageData(0, 0, canvas.width, canvas.height))
  if (!cut) throw new Error("That picture is empty.")
  const [out, pen] = sheet(cut.width, cut.height)
  pen.drawImage(canvas, -cut.left, -cut.top)
  // About the same area for a wide wordmark and a square mark.
  const shape = cut.width / cut.height, width = Math.round(Math.max(40, Math.min(400, 80 * Math.sqrt(shape), svg ? 400 : cut.width)))
  return {file: await png(out, "logo"), tone: toneOf(pen.getImageData(0, 0, out.width, out.height), brand), width}
}

// The same shape in white, for dark backgrounds. `src` is the picture just
// uploaded, still in this tab.
export async function whiteLogo(file) {
  const image = await open(file), [canvas, ink] = sheet(image.naturalWidth, image.naturalHeight)
  ink.drawImage(image, 0, 0); ink.globalCompositeOperation = "source-in"; ink.fillStyle = "#fff"; ink.fillRect(0, 0, canvas.width, canvas.height)
  return png(canvas, "logo-dark")
}
