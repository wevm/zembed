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
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
