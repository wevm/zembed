/**
 * Release gate for the proposed filesystem program. Run the packed SDK without interpreters.
 * A stale text edit must not erase a byte write, even if the old text still matches.
 * @module
 */
import * as assert from 'node:assert/strict'
import { Os } from 'zembed'
import { fs } from 'zembed/programs'

const os = await Os.create({ files: { '/work/log': 'A' }, programs: [fs()] })
const path = 'log'
const reader = os.scope({ permissions: { read: ['/work'] } })
try {
  assert.deepEqual(os.capabilities.languages, [])
  assert.equal('close' in reader, false)
  const first = await reader.scope({}).fs.readText({ path })
  assert.equal(first.text, 'A')
  const edit = { path, oldText: 'A', newText: 'X', ifVersion: first.version }

  // The version proves freshness, never permission. Both routes must deny the same write.
  const denied = { name: 'Os.HostError', code: 'denied' }
  await assert.rejects(reader.fs.edit(edit), denied)
  await assert.rejects(reader.fs.appendFile({ path, data: 'B' }), denied)
  await assert.rejects(reader.scope({ permissions: {} }).fs.readText({ path }), denied)
  assert.throws(() => reader.scope({ permissions: { write: ['/work'] } }), denied)
  assert.deepEqual(await reader.fs.readText({ path }), first)

  const peer = os.scope({})
  assert.equal((await peer.fs.appendFile({ path: '/work/log', data: 'B' })).status, 'committed')
  assert.deepEqual(await os.fs.edit(edit), { status: 'conflict' })
  const second = await reader.fs.readText({ path })
  assert.equal(second.text, 'AB')
  assert.notEqual(second.version, first.version)
  const fresh = await os.fs.edit({ ...edit, ifVersion: second.version })
  assert.equal(fresh.status, 'committed')
  assert.deepEqual(await reader.fs.readFile({ path }), new Uint8Array([88, 66]))

  // A digest would accept the first edit again after the bytes revert to A.
  const reset = await os.fs.writeText({ path, ifVersion: fresh.version, text: 'A' })
  assert.equal(reset.status, 'committed')
  assert.deepEqual(await os.fs.edit(edit), { status: 'conflict' })
  const reverted = await reader.fs.readText({ path })
  assert.equal(reverted.text, 'A')
  assert.equal(reverted.version, reset.version)
  assert.notEqual(reverted.version, first.version)
} finally {
  await os.close()
}
await assert.rejects(reader.fs.readText({ path }), { name: 'Os.HostError', code: 'closed' })
