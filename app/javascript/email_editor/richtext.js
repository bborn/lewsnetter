// Tiptap does the typing. It is mounted inside the email itself, on the block
// being edited, and hands back our small allow-listed markup.
import {Editor, Node, mergeAttributes} from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import Document from "@tiptap/extension-document"
import {clean, detail, TAG, tag, esc} from "../email_blocks/markup.js"

const OneLine = Document.extend({content: "paragraph"})
const mergeTag = (values) => Node.create({
  name: "mergeTag", group: "inline", inline: true, atom: true, selectable: true,
  addAttributes: () => ({
    name: {parseHTML: (el) => el.dataset.tag, renderHTML: (a) => ({"data-tag": a.name})},
    fallback: {parseHTML: (el) => el.dataset.fallback || "", renderHTML: (a) => ({"data-fallback": a.fallback})}
  }),
  parseHTML: () => [{tag: "span[data-tag]"}],
  renderHTML: ({node, HTMLAttributes}) => ["span", mergeAttributes(HTMLAttributes, {class: "lw-tag"}), detail(values, node.attrs.name) || node.attrs.fallback || `${node.attrs.name.replace(/_/g, " ")} missing`]
})

// Tags inside a link's address stay text: only ones between HTML tags become chips.
export const toEditor = (html) => html.split(/(<[^>]*>)/).map((part) => part[0] === "<" ? part
  : part.replace(TAG, (_, name, fallback) => `<span data-tag="${name}" data-fallback="${esc(fallback || "")}">${name}</span>`)).join("")

export function fromEditor(html, inline) {
  const liquid = html.replace(/<span[^>]*data-tag="([^"]*)"[^>]*>.*?<\/span>/g, (all, name) =>
    tag(name, (all.match(/data-fallback="([^"]*)"/) || [])[1]?.replace(/&quot;/g, "'") || ""))
  const out = clean(liquid)
  return inline ? out.replace(/<\/?p>/g, "") : out
}

export function mountText({element, html, inline, label, values, onChange, onSelection, onEnter}) {
  element.innerHTML = ""
  return new Editor({
    element, injectCSS: false,
    extensions: [
      StarterKit.configure({
        document: inline ? false : undefined, heading: false, blockquote: false, code: false, codeBlock: false, horizontalRule: false,
        strike: false, undoRedo: false, dropcursor: false, gapcursor: false, trailingNode: false,
        ...(inline ? {bulletList: false, orderedList: false, listItem: false, listKeymap: false} : {}),
        link: {openOnClick: false, autolink: false, HTMLAttributes: {target: null, rel: null}}
      }),
      ...(inline ? [OneLine] : []), mergeTag(values)
    ],
    content: inline ? `<p>${toEditor(html)}</p>` : toEditor(html),
    editorProps: {
      attributes: {role: "textbox", "aria-label": label, "aria-multiline": String(!inline)},
      handleKeyDown: (_, e) => { if (inline && e.key === "Enter" && !e.shiftKey) { onEnter(); return true } return false }
    },
    onUpdate: ({editor}) => onChange(fromEditor(editor.getHTML(), inline)),
    onSelectionUpdate: onSelection, onTransaction: onSelection
  })
}
