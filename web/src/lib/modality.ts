// Whether the last interaction was a key press or a pointer. Focus goes back
// to the control that opened a panel or flyout only for keyboard users; after
// a click or tap it goes to the device screen, so the next keystroke reaches
// the device instead of a rail button (no global shortcuts, no stolen keys).
let keyboard = false
if (typeof window !== 'undefined') {
  window.addEventListener('keydown', (event) => { if (event.key === 'Tab' || event.key === 'Enter' || event.key === ' ' || event.key === 'Escape' || event.key.startsWith('Arrow')) keyboard = true }, true)
  window.addEventListener('pointerdown', () => { keyboard = false }, true)
}

export const lastInputWasKeyboard = () => keyboard

/** The device screen, where keys go to the device. */
export const deviceScreen = () => document.querySelector<HTMLElement>('[aria-label="Device screen"]')

/** Where focus returns when a panel or flyout closes. */
export function returnFocus(opener: HTMLElement | null) {
  if (keyboard && opener && opener !== document.body && opener.isConnected && opener.getClientRects().length > 0) opener.focus({ preventScroll: true })
  else deviceScreen()?.focus({ preventScroll: true })
}

/**
 * True when focus sits on something real outside a closing popup: not the
 * body, not inside the popup, and not a popup trigger that is closed (where
 * a click on it, closing it, left focus).
 */
export function focusMovedOn(active: Element | null, body: Element | null, popup: Pick<Node, 'contains'> | null) {
  if (!active || active === body || !active.isConnected || popup?.contains(active)) return false
  return !(active.hasAttribute('aria-haspopup') && active.getAttribute('aria-expanded') !== 'true')
}
