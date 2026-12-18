// A tap, told apart from a swipe: a press that ends where it started (within
// `slop` px) and was not cancelled by the browser taking over the gesture
// (a scroll). Keys that act on a tap, never on the press, so a finger
// swiping across a row of them sends nothing.

export const TAP_SLOP = 8

export class Tap<K> {
  private press: { key: K; id: number; x: number; y: number; moved: boolean } | null = null
  private slop: number

  constructor(slop = TAP_SLOP) {
    this.slop = slop
  }

  down(key: K, id: number, x: number, y: number) {
    this.press = { key, id, x, y, moved: false }
  }

  move(id: number, x: number, y: number) {
    const press = this.press
    if (press && press.id === id && Math.hypot(x - press.x, y - press.y) > this.slop) press.moved = true
  }

  /** The key that was tapped, or null when the press moved, was cancelled, or began elsewhere. */
  up(key: K, id: number, x: number, y: number): K | null {
    const press = this.press
    if (!press || press.id !== id) return null
    this.press = null
    if (press.key !== key) return null
    return press.moved || Math.hypot(x - press.x, y - press.y) > this.slop ? null : key
  }

  cancel() {
    this.press = null
  }
}
