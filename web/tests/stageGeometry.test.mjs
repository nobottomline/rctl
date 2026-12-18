import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { clientToNorm, fitScale, ORIENT_DEG } from '../src/lib/stageGeometry.ts'

// A 1440x900 window with the rail on the right (64 px) and a 420 px panel
// beside the stage: the stage is the left 956 x 900, not the window.
const stage = { left: 0, top: 0, width: 956, height: 900 }
// An iPad frame in the device's fixed portrait framebuffer (1640 x 2360),
// shown rotated when the device is in landscape.
const ipad = { cw: 1640, ch: 2360 }

// Where a normalized framebuffer point is drawn: the inverse of clientToNorm,
// written out independently (rotate the centered point by +deg, scale, then
// offset by the stage center).
function normToClient(nx, ny, rect, deg, cw, ch) {
  const r90 = deg === 90 || deg === -90
  const sc = fitScale(rect, r90 ? ch : cw, r90 ? cw : ch)
  const x = (nx - 0.5) * cw
  const y = (ny - 0.5) * ch
  const rad = (deg * Math.PI) / 180
  return [
    rect.left + rect.width / 2 + sc * (x * Math.cos(rad) - y * Math.sin(rad)),
    rect.top + rect.height / 2 + sc * (x * Math.sin(rad) + y * Math.cos(rad)),
  ]
}

const close = (actual, expected) => {
  assert.ok(Math.abs(actual[0] - expected[0]) < 1e-9 && Math.abs(actual[1] - expected[1]) < 1e-9,
    `${actual} != ${expected}`)
}

test('the stage center is the frame center whatever the rotation', () => {
  for (const deg of Object.values(ORIENT_DEG)) {
    close(clientToNorm(478, 450, stage, deg, ipad.cw, ipad.ch), [0.5, 0.5])
  }
})

test('points map exactly inside a stage narrower than the window', () => {
  const points = [[0, 0], [1, 0], [0, 1], [1, 1], [0.25, 0.8], [0.9, 0.1]]
  for (const deg of Object.values(ORIENT_DEG)) {
    for (const [nx, ny] of points) {
      const [cx, cy] = normToClient(nx, ny, stage, deg, ipad.cw, ipad.ch)
      close(clientToNorm(cx, cy, stage, deg, ipad.cw, ipad.ch), [nx, ny])
    }
  }
})

test('a stage offset from the window origin maps from its own origin', () => {
  // The stage offset on both axes (a hairline rail on the left, chrome above)
  // in a 390 x 844 phone viewport: its own origin must be honored.
  const offset = { left: 37, top: 412, width: 316, height: 300 }
  const phone = { cw: 1170, ch: 2532 }
  for (const deg of [0, 90]) {
    const [cx, cy] = normToClient(0.2, 0.7, offset, deg, phone.cw, phone.ch)
    close(clientToNorm(cx, cy, offset, deg, phone.cw, phone.ch), [0.2, 0.7])
  }
  // The window-centered mapping the engine used before would put this tap
  // somewhere else entirely.
  const [cx, cy] = normToClient(0.2, 0.7, offset, 0, phone.cw, phone.ch)
  const windowRect = { left: 0, top: 0, width: 390, height: 844 }
  const wrong = clientToNorm(cx, cy, windowRect, 0, phone.cw, phone.ch)
  assert.ok(Math.abs(wrong[0] - 0.2) > 0.05 || Math.abs(wrong[1] - 0.7) > 0.05)
})

test('the picture letterboxes to the shorter stage side', () => {
  // Landscape iPad picture (2360 x 1640 after rotation) in the 956 x 900 stage
  // is width-bound; the top edge of the picture sits below the stage top.
  const sc = fitScale(stage, ipad.ch, ipad.cw)
  assert.equal(sc, 956 / 2360)
  const [, top] = normToClient(1, 0, stage, -90, ipad.cw, ipad.ch)
  const [, bottom] = normToClient(0, 0, stage, -90, ipad.cw, ipad.ch)
  assert.ok(Math.min(top, bottom) > 0 && Math.max(top, bottom) < 900)
})

test('the engine measures the stage, never the window', async () => {
  const engine = await readFile(new URL('../src/lib/engine.ts', import.meta.url), 'utf8')
  assert.doesNotMatch(engine, /\binner(Width|Height)\b/)
})
