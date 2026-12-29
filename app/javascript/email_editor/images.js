// Gets a picture ready for email before it is uploaded: a type every inbox
// shows, no wider than a sharp screen needs, and without the place and camera
// details a phone stores in it.
const WIDEST = 1200, HEAVY = 1_000_000

const load = async (file) => {
  try { return await createImageBitmap(file) } catch { throw new Error("This browser can’t read that picture. Try a JPG or PNG.") }
}
const encode = (canvas, type) => new Promise((done) => canvas.toBlob(done, type, 0.87))

export async function prepare(file, maxBytes) {
  const limit = `${Math.round(maxBytes / 1048576)} MB`
  if (!file.type.startsWith("image/")) throw new Error("That isn’t a picture.")
  if (file.type === "image/svg+xml") throw new Error("Most inboxes don’t show SVG pictures. Use a PNG or JPG.")
  // Drawing a GIF would keep only its first frame.
  if (file.type === "image/gif") {
    if (file.size > maxBytes) throw new Error(`That GIF is over ${limit}.`)
    return file
  }
  const picture = await load(file), scale = Math.min(1, WIDEST / picture.width)

  const canvas = Object.assign(document.createElement("canvas"), {width: Math.round(picture.width * scale), height: Math.max(1, Math.round(picture.height * scale))})
  const ink = canvas.getContext("2d", {willReadFrequently: true})
  ink.imageSmoothingQuality = "high"
  ink.drawImage(picture, 0, 0, canvas.width, canvas.height)
  // A small PNG is often a logo, which JPEG would blur.
  const crisp = file.type === "image/png" && scale === 1 && file.size < HEAVY
  const png = crisp || (file.type !== "image/jpeg" && seeThrough(ink, canvas)), type = png ? "image/png" : "image/jpeg"
  const blob = await encode(canvas, type)
  if (!blob) throw new Error("That picture is too large for this browser to resize.")
  if (blob.size > maxBytes) throw new Error(`That picture is over ${limit}, even after making it smaller.`)
  return new File([blob], file.name.replace(/\.[^.]*$/, "") + (png ? ".png" : ".jpg"), {type})
}

function seeThrough(ink, {width, height}) {
  const {data} = ink.getImageData(0, 0, width, height)
  for (let i = 3; i < data.length; i += 4) if (data[i] < 250) return true
  return false
}
