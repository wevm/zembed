/**
 * Release gate for the private filesystem. Run the packed SDK without interpreters.
 * A stale text edit must not erase a byte write, even if the old text still matches.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as v8 from 'node:v8'
import { Runtime } from 'zembed/lite'
import { fs } from 'zembed/tools'

// Count live memories in this isolated consumer. The host can retain a closed machine.
const initial = v8.queryObjects(WebAssembly.Memory, { format: 'count' })
const os = await Runtime.create({ files: { '/work/log': 'A' }, tools: [fs()] })
const path = 'log'
const reader = os.scope({ permissions: { read: ['/work'] } })
try {
  assert.equal(v8.queryObjects(WebAssembly.Memory, { format: 'count' }), initial + 1)
  assert.deepEqual(os.capabilities.languages, [])
  assert.equal('close' in reader, false)
  const first = await reader.scope({}).fs.readText(path)
  assert.equal(first.text, 'A')
  const edit = { newText: 'X', oldText: 'A' }
  const original = structuredClone(first.file)

  // The version proves freshness, never permission. Both routes must deny the same write.
  const denied = { name: 'Runtime.HostError', code: 'denied' }
  await assert.rejects(reader.fs.edit(original, edit), denied)
  await assert.rejects(reader.fs.appendFile(path, 'B'), denied)
  const none = { read: [], write: [] }
  await assert.rejects(reader.scope({ permissions: none }).fs.readText(path), denied)
  assert.throws(() => reader.scope({ permissions: { write: ['/work'] } }), denied)
  assert.deepEqual(await reader.fs.readText(path), first)

  const peer = os.scope({})
  assert.equal((await peer.fs.appendFile('/work/log', 'B')).status, 'committed')
  assert.deepEqual(await os.fs.edit(original, edit), { status: 'conflict' })
  const second = await reader.fs.readText(path)
  assert.equal(second.text, 'AB')
  assert.notEqual(second.file.version, first.file.version)
  const fresh = await os.fs.edit(second.file, edit)
  assert.equal(fresh.status, 'committed')
  assert.deepEqual(await reader.fs.readFile(path), new Uint8Array([88, 66]))

  // A digest would accept the first edit again after the bytes revert to A.
  const { file } = await reader.fs.readText(path)
  assert.equal(file.version, fresh.version)
  assert.equal(file.whole, true)
  const reset = await os.fs.writeText(file, 'A')
  assert.equal(reset.status, 'committed')
  assert.deepEqual(await os.fs.edit(original, edit), { status: 'conflict' })
  const reverted = await reader.fs.readText(path)
  assert.equal(reverted.text, 'A')
  assert.equal(reverted.file.version, reset.version)
  assert.notEqual(reverted.file.version, first.file.version)

  // The same text occurs twice, but the reader selected only the second line.
  assert.equal((await os.fs.writeText('lines', 'A\nA')).status, 'committed')
  assert.deepEqual(await os.fs.writeText('lines', 'B'), { status: 'conflict' })
  const line = await reader.fs.readText('lines', { startLine: 2, lineCount: 1 })
  assert.equal(line.file.whole, false)
  assert.equal(line.truncated, false)
  const changed = await os.fs.edit(line.file, { oldText: 'A', newText: 'X' })
  assert.equal(changed.status, 'committed')
  assert.equal((await reader.fs.readText('lines')).text, 'A\nX')
} finally {
  await os.close()
}
assert.equal(v8.queryObjects(WebAssembly.Memory, { format: 'count' }), initial)
await assert.rejects(os.fs.readFile(path), { name: 'Runtime.HostError', code: 'closed' })
await assert.rejects(reader.fs.readText(path), { name: 'Runtime.HostError', code: 'closed' })
