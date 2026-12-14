/** Reopen the native Zig journal through the TypeScript SDK and Wasm planner. @module */
import * as assert from 'node:assert/strict'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const path = process.argv[2]
assert.ok(path, 'Pass the database created by tests/network/sqlite.zig.')
using journal = Net.sqlite({ owner: 'tenant', path })
let sends = 0
await using os = await Os.create({
  host: {
    ...journal,
    binding: 'local',
    async fetch() {
      sends++
      throw new Error('Unexpected dispatch.')
    },
    methods: ['GET'],
  },
  permissions: { net: ['local.test'] },
})

function request(id: string, suffix = '') {
  return os.net.request({ id, method: 'GET', url: `https://local.test/${suffix}` })
}

assert.deepEqual(await request('first'), {
  body: Uint8Array.of(0, 255),
  headers: [['x', 'y']],
  protocol: 'HTTP/1.1',
  reason: 'OK',
  redirects: 0,
  status: 200,
  url: 'https://local.test/',
})
await assert.rejects(request('second', 'timeout'), { code: 'timeout' })
await assert.rejects(request('third', 'cut'), { code: 'uncertain' })
await assert.rejects(request('first', 'other'), { code: 'conflict' })
await assert.rejects(request('fourth'), { code: 'limit' })
assert.equal(sends, 0)
process.stdout.write('Wasm: binary replay, timeout, uncertain, conflict, limit, zero sends\n')
