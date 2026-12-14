/** Recover a guarded edit after another owner appends to the same file. @module */
import * as assert from 'node:assert/strict'
import { Os } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using os = await Os.create({ files: { '/work/log': 'A' }, store })

const { file } = await os.fs.readText({ path: 'log' })
const request = { sequence: 1, stream: 'review' }
const first = await os.fs.edit({ file, newText: 'B', oldText: 'A', request })

await using next = await Os.restore({ store })
await next.fs.appendFile({ data: 'C', path: 'log' })

// Reuse the receipt without replacing the later append.
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')

await using branch = await next.fork()
await branch.fs.writeFile({ data: 'X', mode: 'replace', path: 'log' })
const changes = await branch.diff()

// Publish the reviewed change even after the branch changes again.
await branch.fs.writeFile({ data: 'Y', mode: 'replace', path: 'log' })
const publication = { changes, request: { sequence: 2, stream: 'review' } }
assert.deepEqual(await next.apply(publication), { status: 'committed' })

await using last = await Os.restore({ store })
assert.deepEqual(await last.apply(publication), { status: 'committed' })
assert.equal((await last.fs.readText({ path: 'log' })).text, 'X')
