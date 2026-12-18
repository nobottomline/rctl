import test from 'node:test'
import assert from 'node:assert/strict'
import { closeOverlays, closedFromStage, holdOverlay, openOverlays, subscribeOverlays, SwallowedPresses } from '../src/lib/overlays.ts'

test('the guard follows what is open: an overlay that goes away releases it', () => {
  const releaseA = holdOverlay(() => {})
  const releaseB = holdOverlay(() => {})
  assert.equal(openOverlays(), 2)
  // A flyout whose action left the rail unmounts: only it lets go.
  releaseA()
  releaseA()
  assert.equal(openOverlays(), 1)
  releaseB()
  assert.equal(openOverlays(), 0)
})

test('a press on the stage closes every overlay, wherever it lives', () => {
  const closed = []
  const releases = ['flyout', 'menu', 'panel menu'].map((name) => holdOverlay(() => closed.push(name)))
  let notified = 0
  const unsubscribe = subscribeOverlays(() => notified++)
  closeOverlays(true)
  assert.deepEqual(closed, ['flyout', 'menu', 'panel menu'])
  assert.equal(openOverlays(), 0)
  assert.ok(notified > 0)
  assert.equal(closedFromStage(), true)
  // The overlays' own cleanup after closing is harmless.
  releases.forEach((release) => release())
  assert.equal(openOverlays(), 0)
  unsubscribe()
})

test('a guard left with nothing to close still clears', () => {
  // Self-healing: even if an overlay's close does nothing, the press clears the guard.
  holdOverlay(() => {})
  closeOverlays()
  assert.equal(openOverlays(), 0)
})

function presses() {
  const changes = []
  const swallowed = new SwallowedPresses((swallowing) => changes.push(swallowing))
  return { swallowed, changes }
}

test('a captured press keeps the guard until it ends', () => {
  const { swallowed, changes } = presses()
  swallowed.press(1, true, true)
  assert.equal(swallowed.swallowing, true)
  swallowed.end(2)
  assert.equal(swallowed.swallowing, true)
  swallowed.end(1)
  assert.equal(swallowed.swallowing, false)
  assert.deepEqual(changes, [true, false])
})

test('a press the guard could not capture is never waited for', () => {
  const { swallowed } = presses()
  swallowed.press(7, false, true)
  assert.equal(swallowed.swallowing, false)
})

test('a second finger is swallowed too, and the guard waits for both', () => {
  const { swallowed } = presses()
  swallowed.press(1, true, true)
  swallowed.press(2, true, true)
  swallowed.end(1)
  assert.equal(swallowed.swallowing, true)
  swallowed.end(2)
  assert.equal(swallowed.swallowing, false)
})

test('an end that was never seen cannot hold the guard past the next press', () => {
  const { swallowed } = presses()
  swallowed.press(1, true, true)
  // Pointer 1 ended out of sight; the guard is still up with nothing open.
  // The next press drops it and is itself the last one swallowed.
  swallowed.press(2, true, false)
  swallowed.end(2)
  assert.equal(swallowed.swallowing, false)
})

test('leaving the window drops every swallowed press', () => {
  const { swallowed, changes } = presses()
  swallowed.press(1, true, true)
  swallowed.press(2, true, true)
  swallowed.clear()
  assert.equal(swallowed.swallowing, false)
  swallowed.clear()
  assert.deepEqual(changes, [true, true, false])
})
