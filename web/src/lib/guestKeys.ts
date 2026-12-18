// A guest's keyboard forwarder, with the owner's rules (hooks/useControl):
// keys typed into local UI stay there, focus moving into local UI releases
// what is held, and a held key's release always reaches the device, wherever
// focus is by then. Escape outside local UI hands the keyboard back.

type Key = { code: string; target: EventTarget | null; repeat?: boolean; defaultPrevented?: boolean; isComposing?: boolean; preventDefault(): void }

const LOCAL = 'button, a, input, textarea, select, summary, [contenteditable="true"], [role="dialog"], [role="menu"], [data-local-ui]'

/** Local UI: a control, a field, a dialog, a menu or an open panel. */
export const isLocalTarget = (target: EventTarget | null) =>
  typeof Element !== 'undefined' && target instanceof Element && !!target.closest(LOCAL)

export class GuestKeys {
  private held = new Set<number>()
  private send: (usage: number, down: 0 | 1) => void
  private toUsage: (code: string) => number | undefined | null
  private onEscape: () => void
  private isLocal: (target: EventTarget | null) => boolean

  constructor(
    send: (usage: number, down: 0 | 1) => void,
    toUsage: (code: string) => number | undefined | null,
    onEscape: () => void,
    isLocal: (target: EventTarget | null) => boolean = isLocalTarget,
  ) {
    this.send = send
    this.toUsage = toUsage
    this.onEscape = onEscape
    this.isLocal = isLocal
  }

  keydown(event: Key) {
    if (event.repeat || event.defaultPrevented || event.isComposing || this.isLocal(event.target)) return
    if (event.code === 'Escape') {
      event.preventDefault()
      this.onEscape()
      return
    }
    const usage = this.toUsage(event.code)
    if (!usage) return
    event.preventDefault()
    this.held.add(usage)
    this.send(usage, 1)
  }

  keyup(event: Key) {
    const usage = this.toUsage(event.code)
    if (!usage || !this.held.delete(usage)) return
    if (!this.isLocal(event.target)) event.preventDefault()
    this.send(usage, 0)
  }

  focusin(event: { target: EventTarget | null }) {
    if (this.isLocal(event.target)) this.release()
  }

  release() {
    for (const usage of [...this.held]) {
      this.held.delete(usage)
      this.send(usage, 0)
    }
  }
}
