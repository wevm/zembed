/** Recover a guarded edit after another owner appends to the same file. @module */
import * as assert from 'node:assert/strict'
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using sandbox = await Sandbox.create({ files: { '/work/log': 'A' }, store })
const { file } = await sandbox.fs.readText({ path: 'log' })
const request = { sequence: 1, stream: 'review' }
const first = await sandbox.fs.edit({ file, newText: 'B', oldText: 'A', request })

await using next = await Sandbox.restore({ store })
await next.fs.appendFile({ data: 'C', path: 'log' })
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
