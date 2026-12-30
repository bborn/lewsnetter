// Every block type is defined once here. The same definition drives the
// inspector form, validation of human and agent edits, and the agent's tools.
// `compile` returns MJML for the inside of a column.
import {esc, richText, inlineText, token} from "./markup.js"
import {quietOn, buttonOn, fontStack} from "./brand.js"

const ALIGN = {type: "seg", options: [["left", "Left"], ["center", "Center"], ["right", "Right"]]}
const n = (label, min, max, unit = "px", extra = {}) => ({type: "number", label, min, max, unit, ...extra})
const pad = (top, bottom) => ({padTop: top, padBottom: bottom})

const quiet = (c) => quietOn(c.brand, c.bg)

// Style fields every block shares.
export const FRAME = {
  bg: {type: "color", label: "Background", allowNone: true},
  padTop: n("Space above", 0, 120, "px", {mobile: true}),
  padBottom: n("Space below", 0, 120, "px", {mobile: true})
}

const showsPicture = (b, brand) => !!brand.logo && b.props.show !== "name"

// Two pictures when there is a version for dark backgrounds, and one of them is
// hidden. Hidden inline too, because some inboxes drop the style sheet, and
// from Outlook on Windows, which ignores display:none on a picture.
function logoPicture(b, c) {
  const {logo, name} = c.brand, width = Math.round(Math.min(b.style.width, c.width))
  const img = (src, cls, off) => `<img src="${esc(c.asset(src))}" alt="${esc(name)}" width="${width}" class="${cls}" style="display:${off ? "none" : "inline-block"};width:${width}px;max-width:100%;height:auto;border:0;vertical-align:middle" />`
  const day = c.onDark && logo.dark ? logo.dark : logo.src, night = c.nightDark && logo.dark ? logo.dark : logo.src
  return day === night ? img(day, "lg") : `${img(day, "lg-day")}<!--[if !mso]><!-->${img(night, "lg-night", true)}<!--<![endif]-->`
}

export const BLOCKS = {
  logo: {
    label: "Logo",
    hint: "Your logo, or your name",
    content: {
      show: {type: "seg", label: "Show", options: [["picture", "Logo"], ["name", "Name"]], when: (b, brand) => !!brand.logo},
      href: {type: "url", label: "Links to"}
    },
    style: {
      align: {...ALIGN, label: "Align", mobile: true},
      width: n("Logo width", 40, 400, "px", {inherit: (b, brand) => brand.logo?.width || 160, when: showsPicture}),
      size: n("Text size", 12, 60, "px", {mobile: true, when: (b, brand) => !showsPicture(b, brand)})
    },
    defaults: {props: {href: "", show: "picture"}, style: {align: "center", size: 20, ...pad(28, 24)}},
    compile: (b, c) => {
      const inside = showsPicture(b, c.brand) ? logoPicture(b, c) : esc(c.brand.name)
      return c.text({
        size: b.style.size, lineHeight: 1.2, align: b.style.align, font: "heading", color: c.ink,
        html: b.props.href ? `<a href="${esc(b.props.href)}" style="color:${c.hex(c.ink)};text-decoration:none" class="k-${c.ink}">${inside}</a>` : inside
      })
    }
  },

  heading: {
    label: "Heading",
    text: "inline",
    content: {
      text: {type: "richtext", label: "Text", required: true, max: 200},
      level: {type: "seg", label: "Level", required: true, options: [[1, "H1"], [2, "H2"], [3, "H3"]]}
    },
    style: {
      size: n("Text size", 12, 120, "px", {mobile: true, inherit: (b, brand) => brand.sizes[`h${b.props.level}`]}),
      lineHeight: n("Line height", 0.9, 2, "", {step: 0.05, mobile: true}),
      align: {...ALIGN, label: "Align", mobile: true},
      color: {type: "color", label: "Text color"}
    },
    defaults: {props: {text: "A new heading", level: 2}, style: {lineHeight: 1.15, align: "left", ...pad(24, 8)}},
    compile: (b, c) => {
      const tag = `h${b.props.level}`
      return c.text({
        size: b.style.size, lineHeight: b.style.lineHeight, align: b.style.align, font: "heading", color: b.style.color || c.ink,
        // Written out in full: Premailer drops the "font: inherit" shorthand.
        html: `<${tag} style="margin:0;font-family:${c.font("heading", c.brand.headingWeight)};font-size:${b.style.size}px;line-height:${b.style.lineHeight};font-weight:${c.brand.headingWeight || 400};color:inherit">${inlineText(b.props.text, c)}</${tag}>`
      })
    }
  },

  text: {
    label: "Text",
    text: "block",
    content: {text: {type: "richtext", label: "Text", required: true, max: 20000}},
    style: {
      kind: {type: "seg", label: "Kind", options: [["plain", "Text"], ["label", "Label"]]},
      size: n("Text size", 12, 40, "px", {mobile: true, inherit: (b, brand) => b.style?.kind === "label" ? 13 : brand.sizes.body}),
      lineHeight: n("Line height", 1, 2.4, "", {step: 0.05, mobile: true}),
      align: {...ALIGN, label: "Align", mobile: true},
      color: {type: "color", label: "Text color"}
    },
    defaults: {props: {text: "<p>Write something here.</p>"}, style: {kind: "plain", lineHeight: 1.6, align: "left", ...pad(4, 16)}, kinds: {label: {padBottom: 4}}},
    // A label's capitals are only how it looks. The words stay as written.
    compile: (b, c) => c.text({
      caps: b.style.kind === "label", size: b.style.size, lineHeight: b.style.lineHeight, align: b.style.align, font: "body", color: b.style.color || c.ink,
      html: richText(b.props.text, c)
    })
  },

  image: {
    label: "Image",
    content: {
      src: {type: "image", label: "Image", required: true},
      alt: {type: "text", label: "Alt text", help: "Read aloud, and shown when images are blocked."},
      href: {type: "url", label: "Links to"}
    },
    style: {
      width: n("Width", 10, 100, "%", {mobile: true}),
      radius: n("Corner radius", 0, 60),
      bleed: {type: "toggle", label: "Edge to edge"},
      align: {...ALIGN, label: "Align"}
    },
    defaults: {props: {src: "", alt: "", href: ""}, style: {width: 100, radius: 0, bleed: false, align: "center", ...pad(8, 8)}},
    compile: (b, c) => {
      const inner = b.style.bleed ? c.width : c.width - c.padX * 2
      const px = Math.round(inner * b.style.width / 100)
      return `<mj-image ${c.alt()} src="${esc(c.asset(b.props.src))}" alt="${esc(b.props.alt)}" ${b.props.href ? `href="${esc(b.props.href)}"` : ""} width="${px}px" align="${b.style.align}" border-radius="${b.style.radius}px" padding="0" font-size="14px" ${b.style.width === 100 ? 'fluid-on-mobile="true"' : ""} />`
    }
  },

  button: {
    label: "Button",
    text: "plain",
    content: {
      text: {type: "text", label: "Label", required: true, max: 60},
      href: {type: "url", label: "Links to", required: true}
    },
    style: {
      variant: {type: "seg", label: "Fill", options: [["solid", "Solid"], ["outline", "Outline"]]},
      align: {...ALIGN, label: "Align", mobile: true},
      fill: {type: "color", label: "Color"},
      radius: n("Corner radius", 0, 40, "px", {inherit: (b, brand) => brand.button.radius}),
      size: n("Text size", 12, 28, "px", {inherit: (b, brand) => brand.button.size}),
      padV: n("Height padding", 4, 32, "px", {inherit: (b, brand) => brand.button.padV}),
      padH: n("Side padding", 8, 80, "px", {inherit: (b, brand) => brand.button.padH}),
      full: {type: "toggle", label: "Full width", mobile: true}
    },
    defaults: {props: {text: "Read more", href: ""}, style: {variant: "solid", align: "left", full: false, ...pad(8, 24)}},
    compile: (b, c) => {
      const s = b.style, solid = s.variant === "solid"
      const {fill, label} = buttonOn(c.brand, c.bg, s)
      return `<mj-button ${c.cls(`btn ${solid ? `f-${token(fill)} k-${token(label)}` : `k-${token(fill)} bd-${token(fill)}`}`)} href="${esc(b.props.href || "#")}" align="${s.align}" padding="0" inner-padding="${s.padV}px ${s.padH}px" border-radius="${s.radius}px" font-size="${s.size}px" font-weight="600" line-height="1.25" font-family="${c.font("body", 600)}" color="${c.hex(label)}" background-color="${solid ? c.hex(fill) : "transparent"}" ${solid ? "" : `border="1.5px solid ${c.hex(fill)}"`} ${s.full ? 'width="100%"' : ""}>${esc(b.props.text)}</mj-button>`
    }
  },

  columns: {
    label: "Columns",
    container: true,
    content: {},
    style: {
      ratio: {type: "seg", label: "Widths", options: [["even", "Even"], ["wide-left", "2 : 1"], ["wide-right", "1 : 2"], ["narrow-left", "1 : 4"], ["narrow-right", "4 : 1"]]},
      gap: n("Gap", 0, 60),
      valign: {type: "seg", label: "Line up", options: [["top", "Top"], ["middle", "Middle"]]},
      stack: {type: "seg", label: "Arrange on phones", options: [["stack", "Stack"], ["reverse", "Last first"], ["keep", "Side by side"]]},
      ...Object.fromEntries([1, 2, 3, 4].map((i) => [`bg${i}`, {type: "color", label: `Column ${i} background`, allowNone: true, when: (b) => b.columns?.length >= i}]))
    },
    defaults: {props: {}, style: {ratio: "even", gap: 24, valign: "top", stack: "stack", ...pad(16, 16)}}
  },

  quote: {
    label: "Quote",
    text: "block",
    content: {
      text: {type: "richtext", label: "Quote", required: true, max: 1000},
      by: {type: "text", label: "Who said it", max: 120}
    },
    style: {
      size: n("Text size", 14, 48, "px", {mobile: true, inherit: (b, brand) => brand.sizes.h3}),
      align: {...ALIGN, label: "Align", mobile: true},
      color: {type: "color", label: "Text color"}
    },
    defaults: {props: {text: "<p>What a customer said.</p>", by: "Name"}, style: {align: "left", ...pad(36, 36)}},
    compile: (b, c) => c.text({
      size: b.style.size, lineHeight: 1.4, align: b.style.align, font: "heading", color: b.style.color || c.ink, html: richText(b.props.text, c)
    }) + (b.props.by ? c.text({
      size: 14, lineHeight: 1.4, align: b.style.align, font: "body", color: quiet(c), html: esc(b.props.by), padTop: 14, plain: true
    }) : "")
  },

  coupon: {
    label: "Coupon",
    hint: "A code to copy, in a dashed frame",
    text: "plain",
    content: {text: {type: "text", label: "Code", required: true, max: 30}},
    style: {
      align: {...ALIGN, label: "Align", mobile: true},
      size: n("Text size", 14, 40, "px", {mobile: true}),
      color: {type: "color", label: "Color"},
      full: {type: "toggle", label: "Full width", mobile: true}
    },
    defaults: {props: {text: "YOURCODE"}, style: {align: "center", size: 22, full: false, ...pad(12, 16)}},
    // Without a link, a button is words in a frame.
    compile: (b, c) => {
      const s = b.style, color = s.color || c.ink
      return `<mj-button ${c.cls(`btn cpn k-${token(color)} bd-${token(color)}`)} align="${s.align}" padding="0" inner-padding="14px 28px" border-radius="4px" font-size="${s.size}px" font-weight="700" letter-spacing="2px" line-height="1.25" font-family="${fontStack("Courier New")}" color="${c.hex(color)}" background-color="transparent" border="2px dashed ${c.hex(color)}" ${s.full ? 'width="100%"' : ""}>${esc(b.props.text)}</mj-button>`
    }
  },

  divider: {
    label: "Divider",
    content: {},
    style: {color: {type: "color", label: "Color"}, thickness: n("Thickness", 1, 12), width: n("Width", 5, 100, "%")},
    defaults: {props: {}, style: {thickness: 1, width: 100, ...pad(16, 16)}},
    compile: (b, c) => `<mj-divider ${c.cls(`ln-${token(b.style.color || "line")}`)} border-width="${b.style.thickness}px" border-color="${c.hex(b.style.color || "line")}" width="${b.style.width}%" padding="0" />`
  },

  social: {
    label: "Social links",
    content: {links: {type: "links", label: "Links"}},
    style: {align: {...ALIGN, label: "Align", mobile: true}, size: n("Text size", 12, 24)},
    defaults: {
      props: {links: []},
      style: {align: "center", size: 14, ...pad(24, 4)}
    },
    compile: (b, c) => c.text({
      size: b.style.size, lineHeight: 1.8, align: b.style.align, font: "body", color: c.ink, plain: true,
      html: (b.props.links || []).map(([label, url]) => `<a href="${esc(url)}" class="k-${c.ink}" style="color:${c.hex(c.ink)};text-decoration:underline">${esc(label)}</a>`).join("&nbsp;&nbsp;&nbsp;&nbsp;")
    })
  },

  // CampaignSendCheck looks for `footer-link` and the address beside it in the
  // finished email. Nothing an author writes can carry a class.
  footer: {
    label: "Footer",
    hint: "Address and unsubscribe link, required by law",
    content: {reason: {type: "text", label: "Why they get this", max: 200}},
    style: {align: {...ALIGN, label: "Align", mobile: true}, size: n("Text size", 11, 18)},
    defaults: {props: {reason: "You signed up for our emails."}, style: {align: "center", size: 13, ...pad(12, 36)}},
    compile: (b, c) => c.text({
      size: b.style.size, lineHeight: 1.6, align: b.style.align, font: "body", color: quiet(c), plain: true,
      html: `${[b.props.reason, c.brand.address].filter(Boolean).map((line) => `${esc(line)}<br />`).join("")}<a href="{{ unsubscribe_url }}" class="k-${quiet(c)} footer-link" style="color:${c.hex(quiet(c))};text-decoration:underline">Unsubscribe</a>`
    })
  }
}

export const fieldsOf = (type) => {
  const d = BLOCKS[type]
  return {props: d.content, style: {...d.style, ...FRAME}}
}

let seq = 0
export const newId = () => `${Date.now().toString(36).slice(-4)}${(seq++).toString(36)}${Math.random().toString(36).slice(2, 5)}`

export function make(type, props = {}, style = {}, mobile = {}) {
  const b = {id: newId(), type, props: {...structuredClone(BLOCKS[type].defaults.props), ...props}, style, mobile}
  if (type === "columns") b.columns = props.columns || [[], []]
  delete b.props.columns
  return b
}
