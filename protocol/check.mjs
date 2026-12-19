import { readdir, readFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import Ajv2020 from 'ajv/dist/2020.js'

const root = dirname(fileURLToPath(import.meta.url))
const manifest = JSON.parse(await readFile(resolve(root, 'fixtures/manifest.json'), 'utf8'))
const ajv = new Ajv2020({ allErrors: true, strict: true })
const schemas = new Map()

for (const name of await readdir(resolve(root, 'schemas'))) {
  if (!name.endsWith('.schema.json')) continue
  const schema = JSON.parse(await readFile(resolve(root, 'schemas', name), 'utf8'))
  ajv.compile(schema)
  schemas.set(name, schema)
}

let failed = false
const registered = new Set(['manifest.json'])
for (const entry of manifest.fixtures) {
  const schema = schemas.get(entry.schema)
  if (!schema) throw new Error(`unknown fixture schema: ${entry.schema}`)
  const fixturePath = resolve(root, 'fixtures', entry.path)
  const value = JSON.parse(await readFile(fixturePath, 'utf8'))
  const valid = ajv.validate(schema, value)
  registered.add(entry.path)
  if (valid !== entry.valid) {
    failed = true
    const errors = ajv.errors ? ajv.errorsText(ajv.errors, { separator: '\n    ' }) : 'none'
    process.stderr.write(`${entry.path}: expected valid=${entry.valid}, got ${valid}\n    ${errors}\n`)
  }
}

async function findJSONFiles(directory, prefix = '') {
  const files = []
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    const relative = prefix ? `${prefix}/${entry.name}` : entry.name
    if (entry.isDirectory()) files.push(...(await findJSONFiles(resolve(directory, entry.name), relative)))
    else if (entry.name.endsWith('.json')) files.push(relative)
  }
  return files
}

for (const path of await findJSONFiles(resolve(root, 'fixtures'))) {
  if (!registered.has(path)) {
    failed = true
    process.stderr.write(`${path}: fixture is not registered in fixtures/manifest.json\n`)
  }
}

// The basic guest set must name real permissions; clients rely on it to tell
// which choices work on devices without guest.operations_v1.
const guestPolicy = JSON.parse(await readFile(resolve(root, 'guest-permissions.json'), 'utf8'))
const guestIDs = new Set(guestPolicy.permissions.map((permission) => permission.id))
const basic = guestPolicy.basic_permissions
if (!Array.isArray(basic) || basic.length === 0 || new Set(basic).size !== basic.length) {
  failed = true
  process.stderr.write('guest-permissions.json: basic_permissions must be a non-empty list without duplicates\n')
} else {
  for (const id of basic.filter((id) => !guestIDs.has(id))) {
    failed = true
    process.stderr.write(`guest-permissions.json: basic permission ${id} is not a permission id\n`)
  }
  if (!basic.includes('screen.view')) {
    failed = true
    process.stderr.write('guest-permissions.json: basic_permissions must include screen.view\n')
  }
}

// Controller channels: golden cases must agree with the operation table, and
// frame corpora are replayed through a reference receiver of the framing rules
// in datachannel/controller-transfer-v2.md and controller-terminal-v1.md.
const contract = JSON.parse(await readFile(resolve(root, 'controller-operations.json'), 'utf8'))
const limits = JSON.parse(await readFile(resolve(root, 'limits.json'), 'utf8'))
const operations = new Map(contract.operations.map((operation) => [operation.name, operation]))
const errorCodes = new Set(contract.errors)
const fail = (message) => { failed = true; process.stderr.write(`${message}\n`) }

const requestSchema = schemas.get('controller-operations.schema.json')
// Containers nested in a value, the value itself included. Requests deeper than
// controller_request_depth are refused before parsing, like oversize ones.
const nesting = (value) => value !== null && typeof value === 'object'
  ? 1 + Math.max(0, ...Object.values(value).map(nesting)) : 0
const corpus = JSON.parse(await readFile(resolve(root, 'fixtures/controller-operations-v1.json'), 'utf8'))
// On the camera PeerConnection only controller-operations exists: transfer and
// terminal operations, listening starts and Talk routing need a channel it does
// not have. Recordings too, unless the session has a relay-attested controller
// principal (controller identity v1), whose screen PeerConnection exports them.
const screenOnly = (name, operation, identified) => operation.feature !== 'controller.operations_v1' ||
  ['audio.playback.start', 'audio.microphone.start', 'talk.route.set'].includes(name) ||
  (!identified && (name.startsWith('audio.record.') || name.startsWith('camera.record.')))
for (const testCase of corpus.cases) {
  const where = `controller-operations-v1.json ${testCase.name}`
  for (const scope of testCase.scopes) {
    if (!contract.scopes.includes(scope) && scope !== 'relay.admin') fail(`${where}: unknown scope ${scope}`)
  }
  for (const [index, step] of testCase.steps.entries()) {
    const at = `${where} step ${index}`
    if ((step.request === undefined) === (step.raw === undefined)) fail(`${at}: exactly one of request and raw`)
    if (step.request_bytes !== undefined && step.request?.args?.pad === undefined) fail(`${at}: request_bytes needs args.pad`)
    const { expect } = step
    if ((expect.result === undefined) === (expect.error === undefined)) fail(`${at}: expect exactly one of result and error`)
    if (expect.error !== undefined && !errorCodes.has(expect.error)) fail(`${at}: ${expect.error} is not a contract error`)
    const request = step.request
    const tooDeep = request !== undefined && nesting(request) > limits.controller_request_depth
    const correlated = request !== undefined && Number.isSafeInteger(request.id) && request.id > 0 && !tooDeep &&
      (step.request_bytes === undefined || step.request_bytes <= limits.controller_request_bytes)
    if (expect.id !== undefined && (!correlated || expect.id !== request.id)) fail(`${at}: expect.id must echo a valid request id`)
    if (expect.id === undefined && correlated) fail(`${at}: an error after a valid id is correlated`)
    if (!request) continue
    const schemaValid = ajv.validate(requestSchema, request) && !tooDeep
    const envelopeError = expect.error === 'invalid_request' || expect.error === 'request_too_large'
    if (schemaValid === envelopeError && expect.error !== 'request_too_large') fail(`${at}: schema validity disagrees with the expected envelope result`)
    if (tooDeep && expect.error !== 'invalid_request') fail(`${at}: a request nested deeper than the limit must be invalid_request`)
    if (step.request_bytes > limits.controller_request_bytes && expect.error !== 'request_too_large') fail(`${at}: oversize must be request_too_large`)
    const operation = operations.get(request.op)
    if (!operation) {
      if (schemaValid && expect.error !== 'unknown_operation') fail(`${at}: ${request.op} is not in the operation table`)
      continue
    }
    if (expect.error === 'unknown_operation') fail(`${at}: ${request.op} is a defined operation`)
    if (!testCase.features.includes(operation.feature) && expect.result) fail(`${at}: result requires ${operation.feature}`)
    if (testCase.peer === 'camera' && screenOnly(request.op, operation, testCase.identified === true) && expect.result) fail(`${at}: ${request.op} has no channel on the camera peer`)
    const scope = operation.scope === '@kind' ? operation.kind_scopes[request.args?.kind] : operation.scope
    if (operation.scope !== '@target' && operation.scope !== '@transfer') {
      if (expect.result && !testCase.scopes.includes(scope)) fail(`${at}: result without scope ${scope}`)
      if (expect.error === 'permission_denied' && testCase.scopes.includes(scope)) fail(`${at}: permission_denied while holding ${scope}`)
    }
  }
}

// Same bound as `payload_fill.count` in the frame fixture schemas, enforced
// here too so a malformed corpus cannot make the checker allocate without
// limit.
const maxPayloadFill = 1048576
const frameBytes = (frame) => {
  const object = typeof frame === 'string' ? { hex: frame } : frame
  const bytes = Buffer.from(object.hex ?? '', 'hex')
  const count = object.payload_fill?.count ?? 0
  if (!Number.isInteger(count) || count < 0 || count > maxPayloadFill) throw new Error(`payload_fill.count ${count} is outside 0...${maxPayloadFill}`)
  const fill = Buffer.alloc(count, object.payload_fill?.byte ?? 0)
  return Buffer.concat([bytes, fill])
}
// Returns null for a valid frame sequence or {error, frame}.
function replayTransfer(testCase) {
  const transfers = new Map(testCase.transfers.map((t) => [t.transfer_num, { ...t, next: t.offset ?? 0, acked: 0, written: t.offset ?? 0, ended: false }]))
  for (const [index, frame] of testCase.frames.entries()) {
    const reject = (error) => ({ error, frame: index })
    const from = typeof frame === 'object' && frame.from ? frame.from
      : testCase.direction === 'device_to_controller' ? 'device' : 'controller'
    const bytes = frameBytes(frame)
    if (bytes.length < limits.controller_transfer_header_bytes) return reject('invalid_frame')
    const [version, flags] = bytes
    const number = bytes.readUInt32BE(2)
    const offset = Number(bytes.readBigUInt64BE(6))
    const payload = bytes.subarray(limits.controller_transfer_header_bytes)
    const eof = flags & 1, error = flags & 2, ack = flags & 4
    if (version !== 2 || (flags & ~7) || bytes.readUInt16BE(14) !== 0) return reject('invalid_frame')
    if ((error && (eof || ack)) || (ack && eof) || payload.length > limits.file_chunk_bytes) return reject('invalid_frame')
    if (ack && payload.length) return reject('invalid_frame')
    if (error) {
      const code = payload.toString('utf8')
      if (payload.length > 64 || !errorCodes.has(code)) return reject('invalid_frame')
    }
    const transfer = transfers.get(number)
    if (number === 0 || !transfer || transfer.ended) return reject('unknown_transfer')
    if (error) { transfer.ended = true; continue }
    if (ack) {
      if (from !== 'device' || transfer.kind !== 'write') return reject('invalid_frame')
      if (offset < transfer.acked || offset > transfer.written) return reject('offset_mismatch')
      transfer.acked = offset
      continue
    }
    const sender = transfer.kind === 'read' ? 'device' : 'controller'
    if (from !== sender) return reject('invalid_frame')
    // An upload's eof frame is its last; any later data frame is beyond its size.
    if (transfer.eof) return reject('size_mismatch')
    if (offset !== transfer.next) return reject('offset_mismatch')
    if (transfer.next + payload.length > transfer.size) return reject('size_mismatch')
    transfer.next += payload.length
    transfer.written = transfer.next
    if (eof) {
      if (transfer.next !== transfer.size) return reject('size_mismatch')
      if (transfer.kind === 'read') transfer.ended = true
      else transfer.eof = true
    }
  }
  return null
}
function replayTerminal(testCase) {
  for (const [index, frame] of testCase.frames.entries()) {
    const reject = { error: 'invalid_frame', frame: index }
    if (frame.text !== undefined) {
      if (testCase.from !== 'device') return reject
      let message
      try { message = JSON.parse(frame.text) } catch { return reject }
      if (message?.v !== 1 || !('exit' in message) || (message.exit !== null && !Number.isInteger(message.exit))) return reject
      continue
    }
    const bytes = frameBytes(frame)
    if (testCase.from === 'device') {
      if (bytes.length === 0 || bytes.length > limits.controller_terminal_frame_bytes) return reject
      continue
    }
    if (bytes.length === 0) return reject
    if (bytes[0] === 1) {
      if (bytes.length - 1 > limits.controller_terminal_frame_bytes) return reject
    } else if (bytes[0] === 2) {
      if (bytes.length !== 5) return reject
      const cols = bytes.readUInt16BE(1), rows = bytes.readUInt16BE(3)
      if (cols < 20 || cols > 500 || rows < 5 || rows > 200) return reject
    } else return reject
  }
  return null
}
const compareReplay = (name, expect, outcome) => {
  if (expect.valid && outcome) fail(`${name}: expected valid, got ${outcome.error} at frame ${outcome.frame}`)
  if (expect.error && (!outcome || outcome.error !== expect.error || outcome.frame !== expect.frame)) {
    fail(`${name}: expected ${expect.error} at frame ${expect.frame}, got ${outcome ? `${outcome.error} at frame ${outcome.frame}` : 'valid'}`)
  }
}
const transferCorpus = JSON.parse(await readFile(resolve(root, 'fixtures/controller-transfer-v2.json'), 'utf8'))
for (const testCase of transferCorpus.cases) compareReplay(`controller-transfer-v2.json ${testCase.name}`, testCase.expect, replayTransfer(testCase))
const terminalCorpus = JSON.parse(await readFile(resolve(root, 'fixtures/controller-terminal-v1.json'), 'utf8'))
for (const testCase of terminalCorpus.cases) compareReplay(`controller-terminal-v1.json ${testCase.name}`, testCase.expect, replayTerminal(testCase))

if (failed) process.exitCode = 1
else process.stdout.write(`validated ${manifest.fixtures.length} protocol fixtures, ${corpus.cases.length} controller operation cases, ${transferCorpus.cases.length + terminalCorpus.cases.length} controller frame cases\n`)
