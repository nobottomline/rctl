// Where the control rail goes and how a panel opens, per window shape. Pure,
// so the stage rect each layout leaves can be tested against the input
// mapping (lib/stageGeometry) without a browser.
//
// - Landscape, not a phone: the rail on the right, panels as a resizable
//   split between the stage and the rail (`split`).
// - Portrait (iPad or phone): the rail along the bottom, panels as a detented
//   sheet in the split slot above it (`sheet`). Peek and half shrink the stage
//   to what is left; full covers the stage, which keeps its half size.
// - Phone landscape: the rail on the right, panels as a full-height sheet over
//   the stage and rail (`cover`); the stage keeps its size.
//
// The stage changes size only in split and at peek/half, in one step, never
// animated: every intermediate size would relayout the hardware video overlay.

export type RailSide = 'right' | 'bottom'
export type PanelMode = 'split' | 'sheet' | 'cover'
export type Detent = 'peek' | 'half' | 'full'

/** A window whose short side is under this is a phone. */
export const PHONE_SHORT_SIDE = 500

export const SPLIT_DEFAULT = 420
export const SPLIT_MIN = 320
export const STAGE_MIN = 280
export const SPLITTER = 12
export const DETENTS: readonly Detent[] = ['peek', 'half', 'full']

export function railSide(width: number, height: number): RailSide {
  return width >= height ? 'right' : 'bottom'
}

export function isPhone(width: number, height: number): boolean {
  return Math.min(width, height) < PHONE_SHORT_SIDE
}

export function panelMode(width: number, height: number): PanelMode {
  if (railSide(width, height) === 'bottom') return 'sheet'
  return isPhone(width, height) ? 'cover' : 'split'
}

/** The split panel's width in a container of `container` px (stage + splitter + panel). */
export function clampSplit(size: number, container: number): number {
  const max = Math.max(SPLIT_MIN, container - SPLITTER - STAGE_MIN)
  return Math.round(Math.min(max, Math.max(SPLIT_MIN, size)))
}

/**
 * The height of the sheet's slot at a detent, in a container of `container`
 * px (stage + sheet, above the rail). Full reserves the half slot: the sheet
 * then covers the stage instead of squeezing it to nothing.
 */
export function detentSlot(detent: Detent, container: number): number {
  const half = Math.round(container / 2)
  if (detent !== 'peek') return half
  return Math.min(half, Math.max(220, Math.round(container * 0.36)))
}

/** The detent a drag of `dy` px (negative is up) from `from` settles on, or null to close. */
export function settleDetent(from: Detent, dy: number): Detent | null {
  const index = DETENTS.indexOf(from)
  if (dy < -48) return DETENTS[Math.min(DETENTS.length - 1, index + (dy < -240 ? 2 : 1))]
  if (dy > 48) return index === 0 ? (dy > 96 ? null : from) : DETENTS[Math.max(0, index - (dy > 240 ? 2 : 1))]
  return from
}

export type StageBox = { left: number; top: number; width: number; height: number }

/**
 * The stage's rect for a layout: the window minus the rail (thickness
 * `rail`, 0 when hidden) and, in split or a sheet at peek/half, the panel.
 * Matches StageLayout's flex arithmetic; the browser test checks the two
 * agree.
 */
export function stageBox(
  width: number,
  height: number,
  rail: number,
  panel: { open: boolean; split?: number; detent?: Detent },
): StageBox {
  const mode = panelMode(width, height)
  const side = railSide(width, height)
  const area = side === 'right' ? { width: width - rail, height } : { width, height: height - rail }
  if (!panel.open || mode === 'cover') return { left: 0, top: 0, ...area }
  if (mode === 'split') {
    const pane = clampSplit(panel.split ?? SPLIT_DEFAULT, area.width)
    return { left: 0, top: 0, width: area.width - SPLITTER - pane, height: area.height }
  }
  const slot = detentSlot(panel.detent ?? 'peek', area.height)
  return { left: 0, top: 0, width: area.width, height: area.height - slot }
}
