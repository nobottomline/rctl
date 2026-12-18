import test from 'node:test'
import assert from 'node:assert/strict'
import { fitRail, railLength, RAIL_GAP, RAIL_SEPARATOR, RAIL_SLOT, RAIL_SLOT_TOUCH } from '../src/lib/railFit.ts'

const owner = [
  { id: 'home', group: 'device', priority: 100 },
  { id: 'lock', group: 'device', priority: 99 },
  { id: 'keyboard', group: 'device', priority: 90 },
  { id: 'sound', group: 'device', priority: 89 },
  { id: 'mic', group: 'device', priority: 80 },
  { id: 'display', group: 'device', priority: 79 },
  { id: 'files', group: 'tools', priority: 60 },
  { id: 'media', group: 'tools', priority: 50 },
  { id: 'system', group: 'tools', priority: 40 },
  { id: 'console', group: 'tools', priority: 55 },
  { id: 'terminal', group: 'tools', priority: 58 },
]

test('length counts slots, gaps and one separator per group change', () => {
  assert.equal(railLength([]), 0)
  assert.equal(railLength(owner.slice(0, 1)), RAIL_SLOT)
  assert.equal(railLength(owner), 11 * RAIL_SLOT + 10 * RAIL_GAP + RAIL_SEPARATOR)
})

test('everything stays when the rail is long enough', () => {
  assert.equal(fitRail(owner, 2000).size, owner.length)
})

test('tools leave before device buttons, lowest priority first', () => {
  const six = railLength(owner.slice(0, 6))
  assert.deepEqual([...fitRail(owner, six)].sort(), ['display', 'home', 'keyboard', 'lock', 'mic', 'sound'])
  // Room for one tool too: the highest-priority one (Files), not the next in order.
  const seven = fitRail(owner, six + RAIL_SEPARATOR + RAIL_GAP + RAIL_SLOT)
  assert.ok(seven.has('files') && !seven.has('media') && seven.size === 7)
})

test('nothing of lower priority squeezes in behind an item that did not fit', () => {
  const items = [
    { id: 'a', group: 'x', priority: 3 },
    { id: 'b', group: 'y', priority: 2 }, // needs a separator, does not fit
    { id: 'c', group: 'x', priority: 1 }, // would fit without one, but stays out
  ]
  assert.deepEqual([...fitRail(items, RAIL_SLOT * 2 + RAIL_GAP)], ['a'])
})

test('a rail shorter than one button holds none', () => {
  assert.equal(fitRail(owner, RAIL_SLOT - 1).size, 0)
})

test('touch slots are larger, so fewer of them fit in the same rail', () => {
  const length = railLength(owner.slice(0, 6))
  assert.equal(fitRail(owner, length).size, 6)
  assert.ok(fitRail(owner, length, RAIL_SLOT_TOUCH).size < 6)
  assert.equal(railLength(owner.slice(0, 6), RAIL_SLOT_TOUCH), 6 * RAIL_SLOT_TOUCH + 5 * RAIL_GAP)
})

test('an open flyout closes when its action leaves the place it opened from', async () => {
  const { railOpenStill } = await import('../src/lib/railFit.ts')
  const mic = { id: 'mic', flyout: {} }
  const macro = { id: 'macro', flyout: {} }
  const home = { id: 'home' }
  const open = { id: 'mic', fromMenu: false }
  assert.equal(railOpenStill(open, [home, mic], [], false), open)
  // A resize moved Microphone into the menu: its rail flyout is gone.
  assert.equal(railOpenStill(open, [home], [mic], false), null)
  // And the other way: opened from the menu, now back on the rail.
  assert.equal(railOpenStill({ id: 'mic', fromMenu: true }, [home, mic], [], false), null)
  assert.deepEqual(railOpenStill({ id: 'mic', fromMenu: true }, [home], [mic], false), { id: 'mic', fromMenu: true })
  // The macro stopped: its action is gone.
  assert.equal(railOpenStill({ id: 'macro', fromMenu: false }, [home, mic], [], false), null)
  assert.ok(railOpenStill({ id: 'macro', fromMenu: false }, [macro, home], [], false))
  // An action without a flyout never holds one open.
  assert.equal(railOpenStill({ id: 'home', fromMenu: false }, [home], [], false), null)
  // The guest's identity card lives as long as the identity does.
  assert.ok(railOpenStill({ id: 'identity', fromMenu: false }, [], [], true))
  assert.equal(railOpenStill({ id: 'identity', fromMenu: false }, [], [], false), null)
  assert.equal(railOpenStill(null, [mic], [], true), null)
})
