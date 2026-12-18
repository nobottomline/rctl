import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// The device client carries a copy of the relay admin's theme model (one
// single-file bundle cannot import across packages). Drift would split the
// shared storage format, so the copy must match below its header note.
test('device theme model matches the relay admin copy', async () => {
  const admin = await readFile(new URL('../../relay/web-admin/src/lib/theme/theme.ts', import.meta.url), 'utf8')
  const device = await readFile(new URL('../src/lib/theme/theme.ts', import.meta.url), 'utf8')
  assert.equal(device.split('\n').slice(4).join('\n'), admin)
})
