/** Drive the TypeScript SDK over the transfer test's single-flight ASCII pipe. @module */
import * as assert from 'node:assert/strict'
import * as readline from 'node:readline'
import { Mount, Os } from '../../bindings/ts/src/lite/index.js'
import { fs } from '../../bindings/ts/src/programs/index.js'

const input = readline.createInterface({ input: process.stdin })
const lines = input[Symbol.asyncIterator]()

async function rpc(fields: readonly (boolean | number | string)[]) {
  process.stdout.write(`${fields.join('\t')}\n`)
  const line = await lines.next()
  assert.ok(!line.done && line.value.length <= 128)
  return line.value
}

const binding = { incarnation: 'first', provider: 'sqlite', tenant: 'demo', workspace: 'docs' }
const worker: Mount.Worker = {
  binding: () => binding,
  async claim(expected, grants) {
    const { tenant, provider, workspace, incarnation } = expected
    const { read, write, maxBytes } = grants
    const fields = ['claim', tenant, provider, workspace, incarnation, !!read, !!write, maxBytes]
    return Number(await rpc(fields))
  },
  async execute(epoch, request) {
    const { bytes, id, op, path } = request
    assert.equal(request.expectedRevision, undefined)
    const response = await rpc(['execute', epoch, op, id, path, Buffer.from(bytes).toString()])
    const [revision, value] = response.split('\t')
    assert.ok(value)
    return { bytes: Buffer.from(value), revision: Number(revision) }
  },
}

try {
  const grants = { maxBytes: 16, read: true, write: true }
  await using os = await Os.create({
    mounts: { '/w': { binding, grants, worker } },
    programs: [fs()],
  })
  const session = await os.mount()
  const append = { bytes: Buffer.from('AB'), id: 'b', op: 'append', path: '/w/log' } as const
  const saved = await session.execute(append)
  const fresh = await session.execute({
    bytes: new Uint8Array(),
    id: 'read',
    op: 'read',
    path: '/w/log',
  })
  const reader = await os.scope({ mount: { ...grants, write: false } }).mount()
  await assert.rejects(reader.execute(append), new Mount.MountError('denied'))
  const before = Buffer.from(saved.bytes).toString()
  const after = Buffer.from(fresh.bytes).toString()
  process.stdout.write(`done\t${saved.revision}\t${before}\t${fresh.revision}\t${after}\tdenied\n`)
} finally {
  input.close()
  process.stdin.destroy()
}
