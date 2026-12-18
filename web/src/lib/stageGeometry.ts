// Where the device picture sits inside the stage, and how a point in the
// browser maps back to the device's framebuffer. Pure functions so the mapping
// can be tested without a browser.
//
// The stage is no longer the whole window: the control rail and the split
// panel take part of it. Every measurement is therefore relative to the
// stage's own client rect, never to innerWidth/innerHeight.

export type StageRect = { left: number; top: number; width: number; height: number }

/** UIInterfaceOrientation -> CSS rotation (deg) that makes content upright. */
export const ORIENT_DEG: Record<number, number> = { 1: 0, 2: 180, 3: -90, 4: 90 }

/** Scale that fits a bbW x bbH box inside the stage (object-fit: contain). */
export function fitScale(rect: StageRect, bbW: number, bbH: number): number {
  return Math.min(rect.width / bbW, rect.height / bbH)
}

/**
 * Maps a client (px) point on the displayed, rotated and scaled picture back
 * to normalized framebuffer coordinates. The picture is centered in the stage
 * and rotated by `deg`; cw x ch is the frame in the device's fixed space.
 */
export function clientToNorm(
  cx: number,
  cy: number,
  rect: StageRect,
  deg: number,
  cw: number,
  ch: number,
): [number, number] {
  const rad = (-deg * Math.PI) / 180
  const r90 = deg === 90 || deg === -90
  const sc = fitScale(rect, r90 ? ch : cw, r90 ? cw : ch)
  const dx = (cx - (rect.left + rect.width / 2)) / sc
  const dy = (cy - (rect.top + rect.height / 2)) / sc
  const rx = dx * Math.cos(rad) - dy * Math.sin(rad)
  const ry = dx * Math.sin(rad) + dy * Math.cos(rad)
  return [(rx + cw / 2) / cw, (ry + ch / 2) / ch]
}
