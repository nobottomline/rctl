import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { clientToNorm, fitScale, ORIENT_DEG } from '../src/lib/stageGeometry.ts'
import { clampSplit, detentSlot, panelMode, settleDetent, stageBox, SPLIT_DEFAULT, STAGE_MIN } from '../src/lib/panelLayout.ts'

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

// Every layout the client can be in, as StageLayout lays it out: the window,
// the rail column's thickness (52 px rail + 16 px gutters), the panel state,
// and the stage rect the browser measured for it in Chromium and WebKit
// (fixture, see web/README.md). The pure model and the real layout agree.
const RAIL = 68
const LAYOUTS = [
  { name: 'desktop 1440x900, no panel', w: 1440, h: 900, panel: { open: false }, stage: [1372, 900], mode: 'split' },
  { name: 'desktop 1440x900, split at 420', w: 1440, h: 900, panel: { open: true }, stage: [940, 900], mode: 'split' },
  { name: 'desktop 1440x900, split dragged to 666', w: 1440, h: 900, panel: { open: true, split: 666 }, stage: [694, 900], mode: 'split' },
  { name: 'desktop 1280x800, split at 420', w: 1280, h: 800, panel: { open: true }, stage: [780, 800], mode: 'split' },
  { name: 'iPad landscape 1180x820, split', w: 1180, h: 820, panel: { open: true }, stage: [680, 820], mode: 'split' },
  { name: 'iPad portrait 820x1180, sheet at peek', w: 820, h: 1180, panel: { open: true, detent: 'peek' }, stage: [820, 712], mode: 'sheet' },
  { name: 'iPad portrait 820x1180, sheet at half', w: 820, h: 1180, panel: { open: true, detent: 'half' }, stage: [820, 556], mode: 'sheet' },
  { name: 'iPad portrait 820x1180, sheet at full', w: 820, h: 1180, panel: { open: true, detent: 'full' }, stage: [820, 556], mode: 'sheet' },
  { name: 'phone 390x844, sheet at peek', w: 390, h: 844, panel: { open: true, detent: 'peek' }, stage: [390, 497], mode: 'sheet' },
  { name: 'phone 390x844, sheet at half', w: 390, h: 844, panel: { open: true, detent: 'half' }, stage: [390, 388], mode: 'sheet' },
  { name: 'phone landscape 844x390, cover sheet', w: 844, h: 390, panel: { open: true }, stage: [776, 390], mode: 'cover' },
  { name: 'phone 320x640, no panel', w: 320, h: 640, panel: { open: false }, stage: [320, 572], mode: 'sheet' },
]

test('each window shape gets its panel presentation', () => {
  for (const layout of LAYOUTS) assert.equal(panelMode(layout.w, layout.h), layout.mode, layout.name)
})

test('the model gives the stage rect the browser measured in every layout', () => {
  for (const layout of LAYOUTS) {
    const box = stageBox(layout.w, layout.h, RAIL, layout.panel)
    assert.deepEqual([box.width, box.height], layout.stage, layout.name)
  }
})

test('input maps exactly in every layout, rotation and detent', () => {
  const frames = [ipad, { cw: 1170, ch: 2532 }]
  const points = [[0, 0], [1, 1], [0.12, 0.08], [0.88, 0.9], [0.5, 0.5]]
  for (const layout of LAYOUTS) {
    const rect = stageBox(layout.w, layout.h, RAIL, layout.panel)
    for (const deg of Object.values(ORIENT_DEG)) {
      for (const { cw, ch } of frames) {
        for (const [nx, ny] of points) {
          const [cx, cy] = normToClient(nx, ny, rect, deg, cw, ch)
          // The picture stays inside the stage: no part of it under the panel or the rail.
          assert.ok(cx >= rect.left - 1e-9 && cx <= rect.left + rect.width + 1e-9 && cy >= rect.top - 1e-9 && cy <= rect.top + rect.height + 1e-9, `${layout.name} ${deg}`)
          close(clientToNorm(cx, cy, rect, deg, cw, ch), [nx, ny])
        }
      }
    }
  }
})

test('a full sheet covers the stage instead of squeezing it', () => {
  for (const container of [1112, 776, 500]) {
    assert.equal(detentSlot('full', container), detentSlot('half', container))
    assert.ok(detentSlot('peek', container) <= detentSlot('half', container))
    assert.ok(detentSlot('peek', container) >= Math.min(220, container / 2))
  }
})

test('the split never squeezes the stage below its minimum', () => {
  assert.equal(clampSplit(SPLIT_DEFAULT, 1372), SPLIT_DEFAULT)
  assert.equal(clampSplit(5000, 1372), 1372 - 12 - STAGE_MIN)
  assert.equal(clampSplit(10, 1372), 320)
})

test('a drag on the grabber settles on the nearest detent, or closes from peek', () => {
  assert.equal(settleDetent('peek', -60), 'half')
  assert.equal(settleDetent('peek', -300), 'full')
  assert.equal(settleDetent('half', 20), 'half')
  assert.equal(settleDetent('full', 120), 'half')
  assert.equal(settleDetent('full', 260), 'peek')
  assert.equal(settleDetent('peek', 60), 'peek')
  assert.equal(settleDetent('peek', 140), null)
})

test('the engine measures the stage, never the window', async () => {
  const engine = await readFile(new URL('../src/lib/engine.ts', import.meta.url), 'utf8')
  assert.doesNotMatch(engine, /\binner(Width|Height)\b/)
  // Both clients refit the picture when the stage (not the window) resizes.
  for (const file of ['../src/hooks/useControl.ts', '../src/GuestControl.tsx']) {
    const source = await readFile(new URL(file, import.meta.url), 'utf8')
    assert.match(source, /new ResizeObserver\([^)]*\)[\s\S]{0,80}\.observe\((stage|surface)\)/, file)
  }
})
