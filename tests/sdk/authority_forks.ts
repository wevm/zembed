/** Check fork grants, review visibility and owner-only publication. @module */
import * as assert from 'node:assert/strict'
import { Os } from '../../bindings/ts/dist/lite/index.js'
import { fs } from '../../bindings/ts/dist/programs/index.js'

const denied = new Os.HostError('denied')
const files = { '/work/a': 'A', '/work/b': 'B' }
const limit = new Os.HostError('limit')
await using owner = await Os.create({
  files,
  limits: { fuel: 50_000, ioBytes: 2, memoryBytes: 4 << 20, outputBytes: 3, pipeBytes: 4 },
  permissions: { read: ['/work/a', '/work/b'], write: ['/work/a'] },
  programs: [fs()],
})
await using branch = await owner.fork()
const view = branch.scope({
  limits: { fuel: 50_000, memoryBytes: 4 << 20 },
  permissions: { read: ['/work/a'] },
})
assert.throws(() => branch.scope({ limits: { fuel: 50_001 } }), limit)
assert.throws(() => branch.scope({ limits: { memoryBytes: (4 << 20) + 1 } }), limit)
for (const limits of [{ ioBytes: 3 }, { outputBytes: 4 }, { pipeBytes: 5 }])
  assert.throws(() => branch.scope({ limits }), limit)
const low = view.scope({ limits: { fuel: 30_000, memoryBytes: 3 << 20 } })
assert.throws(() => low.scope({ limits: { fuel: 30_001 } }), limit)
assert.throws(() => low.scope({ limits: { memoryBytes: (3 << 20) + 1 } }), limit)
process.stdout.write('fork ceilings: equal allow, lower allow, raise fuel/memory limit\n')

assert.equal((await low.fs.readText({ path: 'a' })).text, 'A')
await assert.rejects(low.fs.readFile({ path: 'b' }), denied)
assert.throws(() => low.scope({ permissions: { write: ['/work/a'] } }), denied)
await assert.rejects(low.fs.appendFile({ data: 'X', path: 'a' }), denied)
await assert.rejects(branch.fs.appendFile({ data: 'X', path: 'b' }), denied)
await branch.fs.appendFile({ data: 'X', path: 'a' })
assert.equal((await low.fs.readText({ path: 'a' })).text, 'AX')
process.stdout.write('fork grants: write a allow, write b deny, restore write deny\n')

const changes = await branch.diff()
const bytes = new TextEncoder()
assert.deepEqual(changes.entries, [
  { after: bytes.encode('AX'), before: bytes.encode('A'), path: bytes.encode('/work/a') },
])
await using other = await Os.create({
  files,
  permissions: { read: ['/work/a'], write: ['/work/b'] },
  programs: [fs()],
})
await using blind = await other.fork()
// Even an empty review would reveal whether a blind replacement matched the original.
await assert.rejects(blind.diff(), denied)
await blind.fs.writeFile({ data: 'B', mode: 'replace', path: 'b' })
await assert.rejects(blind.fs.readFile({ path: 'b' }), denied)
await assert.rejects(blind.diff(), denied)
process.stdout.write('fork review: a A->AX, blind empty deny, blind same bytes deny\n')

assert.deepEqual(await other.apply({ changes }), { status: 'conflict' })
assert.equal((await other.fs.readText({ path: 'a' })).text, 'A')
assert.deepEqual(await owner.apply({ changes }), { status: 'committed' })
assert.equal((await owner.fs.readText({ path: 'a' })).text, 'AX')
assert.equal((await owner.fs.readText({ path: 'b' })).text, 'B')
process.stdout.write('fork apply: foreign conflict A, owner committed AX B\n')
