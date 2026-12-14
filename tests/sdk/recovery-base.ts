/** @module Check admission from an installed package without the script image. */
import * as assert from 'node:assert/strict'
import { Os, Recovery } from 'zembed'

const store = Recovery.memory()
const owner = await Os.createStored({ grants: 31, store })
const initial = await store.load('default')
const request = {
  arguments: new TextEncoder().encode('"B"'),
  call: 1,
  id: 'copy',
  snapshot: Uint8Array.of(1),
  tool: 'append',
}
await assert.rejects(owner.checkpointCell(request), { code: 'ENOENT' })
assert.deepEqual(await store.load('default'), initial)
const script = { id: 'sum', name: 'python', source: new TextEncoder().encode('print(42)') } as const
await assert.rejects(owner.spawnScript(script), { code: 'ENOENT' })
assert.deepEqual(await store.load('default'), initial)

await owner.scope({ grants: 1, fuel: 4 })
const scoped = await store.load('default')
await assert.rejects(owner.checkpointCell(request), { code: 'permission-denied' })
await assert.rejects(owner.spawnScript(script), { code: 'permission-denied' })
assert.deepEqual(await store.load('default'), scoped)
await owner.spawn({ id: 'copy', name: 'cat', stdin: Uint8Array.of(65, 66) })
assert.deepEqual(await owner.wait('copy'), {
  fuel: 4,
  status: 'exited',
  stdout: Uint8Array.of(65, 66),
})
