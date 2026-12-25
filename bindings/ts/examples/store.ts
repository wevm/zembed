/** Recover a guarded edit after another owner appends to the same file. @module */
import * as assert from 'node:assert/strict'
import { Runtime } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using runtime = await Runtime.create({ files: { '/work/log': 'A' }, store })
const { file } = await runtime.fs.readText('log')
const request = { sequence: 1, stream: 'review' }
const first = await runtime.fs.edit(file, { newText: 'B', oldText: 'A', request })

await using next = await Runtime.restore({ store })
await next.fs.appendFile('log', 'C')
const retry = await next.fs.edit(file, { newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText('log')).text, 'BC')
