import { useEffect, useRef } from "react"
import { modalOpen } from "@/lib/dialogs"

const TYPING = "input, textarea, select, [contenteditable=true], [role=combobox]"
const OPEN_MENU = '[role="menu"], [role="listbox"]'

/** The focus target of the row for `id` (see ItemRow). */
export function rowFocusTarget(id: string): HTMLElement | null {
  return document.querySelector<HTMLElement>(
    `[data-row-id="${CSS.escape(id)}"] [data-row-focus]`
  )
}

/**
 * ↑/↓ and j/k through a list, in the order shown.
 *
 * With a record open, the keys move the selection (the inspector follows,
 * and the row is scrolled into view). With none open they move focus from
 * row to row, and Enter opens the focused one. Keys are ignored while
 * typing, with a modifier held, under a dialog that holds the page, or
 * while a menu is open.
 */
export function useListStepping({
  ids,
  selectedId,
  onSelect,
  enabled = true,
}: {
  /** Row ids in the order the list shows them (after search and filters). */
  ids: string[]
  selectedId?: string
  /** Select another row; called with `replace` semantics in mind. */
  onSelect: (id: string) => void
  enabled?: boolean
}) {
  const latest = useRef({ ids, selectedId, onSelect })
  useEffect(() => {
    latest.current = { ids, selectedId, onSelect }
  })

  useEffect(() => {
    if (!enabled) return
    const onKey = (event: KeyboardEvent) => {
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return
      const step =
        event.key === "ArrowDown" || event.key === "j"
          ? 1
          : event.key === "ArrowUp" || event.key === "k"
            ? -1
            : 0
      if (!step) return
      const target = event.target as HTMLElement | null
      if (target?.closest(TYPING)) return
      if (modalOpen() || document.querySelector(OPEN_MENU)) return
      const { ids, selectedId, onSelect } = latest.current
      if (!ids.length) return

      if (selectedId) {
        event.preventDefault()
        const at = ids.indexOf(selectedId)
        const next = at < 0 ? ids[0] : ids[Math.min(ids.length - 1, Math.max(0, at + step))]
        if (next && next !== selectedId) onSelect(next)
        return
      }
      // Nothing open: walk focus over the rows.
      const focused = (document.activeElement as HTMLElement | null)?.closest<HTMLElement>("[data-row-id]")
      const at = focused ? ids.indexOf(focused.dataset.rowId ?? "") : -1
      const next = at < 0 ? (step > 0 ? ids[0] : ids[ids.length - 1]) : ids[at + step]
      if (!next) return
      event.preventDefault()
      const el = rowFocusTarget(next)
      el?.focus({ preventScroll: true })
      el?.closest("[data-row-id]")?.scrollIntoView({ block: "nearest" })
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [enabled])

  // The selected row stays in view as the selection moves.
  useEffect(() => {
    if (!enabled || !selectedId) return
    document
      .querySelector(`[data-row-id="${CSS.escape(selectedId)}"]`)
      ?.scrollIntoView({ block: "nearest" })
  }, [enabled, selectedId])
}
