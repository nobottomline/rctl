/**
 * Copies text and says whether it worked.
 *
 * Where the async Clipboard API exists (a secure context: HTTPS or
 * localhost), a promise of text is handed to it at once, so Safari still
 * counts the copy as part of the click while the text is being made (a
 * link the server checks or creates, say).
 *
 * A self-hosted server reached over plain HTTP on the local network has no
 * Clipboard API at all. There the copy runs through the editing command,
 * which browsers allow only while they still count the click: Safari stops
 * counting once a network request comes back. So `now`, the value as it
 * stands at the click (the link already on screen), is copied at once, and
 * the promise is copied again only if it turns out different.
 */
export async function copyText(
  text: string | Promise<string>,
  { now }: { now?: string | null } = {}
): Promise<boolean> {
  if (typeof text === "string") return copyString(text)
  if (typeof ClipboardItem !== "undefined" && navigator.clipboard?.write) {
    try {
      await navigator.clipboard.write([
        new ClipboardItem({
          "text/plain": text.then((t) => new Blob([t], { type: "text/plain" })),
        }),
      ])
      return true
    } catch {
      // A refused write, or text that failed to arrive: try below.
    }
  }
  const early = now ? copyInGesture(now) : false
  const value = await text.catch(() => null)
  if (value === null) return false
  if (early && value === now) return true
  return copyString(value)
}

async function copyString(text: string) {
  // Written at once, still inside the click, before anything the caller
  // does next (opening a tab) takes the focus away.
  if (navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text)
      return true
    } catch {
      // The document lost focus, or a policy refused: try the old way.
    }
  }
  return copyInGesture(text)
}

/**
 * The editing command, set up so nothing on screen changes: the copy event
 * carries the exact text (line breaks included), and a selection of an
 * invisible copy is there only because Safari enables the command when
 * something is selected. The selection is made without moving the focus,
 * which a dialog would take back (losing the selection) and a keyboard user
 * would lose; the page does not scroll and nothing flashes, because all of
 * it is undone before the browser paints. The person's own selection comes
 * back afterwards.
 */
function copyInGesture(text: string) {
  if (typeof document === "undefined" || !document.body) return false
  const focused =
    document.activeElement instanceof HTMLElement
      ? document.activeElement
      : null
  const selection = document.getSelection()
  const kept: Range[] = []
  if (selection)
    for (let i = 0; i < selection.rangeCount; i++)
      kept.push(selection.getRangeAt(i))

  // Inside the open dialog when there is one: a modal dialog makes the rest
  // of the page inert, and inert text cannot be selected.
  const host =
    focused?.closest<HTMLElement>("[role='dialog'], [role='alertdialog']") ??
    document.body
  const mark = document.createElement("span")
  mark.textContent = text
  mark.setAttribute("aria-hidden", "true")
  Object.assign(mark.style, {
    position: "fixed",
    top: "0",
    left: "0",
    width: "1px",
    height: "1px",
    overflow: "hidden",
    clipPath: "inset(50%)",
    whiteSpace: "pre",
    userSelect: "text",
    webkitUserSelect: "text",
    pointerEvents: "none",
  } satisfies Partial<CSSStyleDeclaration>)

  let written = false
  const onCopy = (event: ClipboardEvent) => {
    if (!event.clipboardData) return
    event.clipboardData.setData("text/plain", text)
    event.preventDefault()
    // A copy handler further in (a link that rewrites its own copy) must
    // not change what the button copies.
    event.stopImmediatePropagation()
    written = true
  }

  let ok = false
  host.append(mark)
  document.addEventListener("copy", onCopy, true)
  try {
    if (selection) {
      const range = document.createRange()
      range.selectNodeContents(mark)
      selection.removeAllRanges()
      selection.addRange(range)
    }
    ok = document.execCommand("copy")
  } catch {
    // Refused outright: reported as not copied below.
  } finally {
    document.removeEventListener("copy", onCopy, true)
    mark.remove()
    if (selection) {
      selection.removeAllRanges()
      for (const range of kept) selection.addRange(range)
    }
    if (focused && document.activeElement !== focused)
      focused.focus({ preventScroll: true })
  }
  // Some browsers report success without letting the page write; the copy
  // event is the proof, and the selection the fallback when it never came.
  return ok || written
}
