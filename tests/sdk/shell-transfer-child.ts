/** Drive the shell checkpoint and the mount over the transfer test's ASCII pipe. @module */
import * as assert from 'node:assert/strict'
import * as readline from 'node:readline'
import type { Recovery } from '../../bindings/ts/src/index.js'
import { Mount, Os } from '../../bindings/ts/src/lite/index.js'
import { fs, sh } from '../../bindings/ts/src/programs/index.js'

const [, , source, incarnation, write] = process.argv
assert.ok(source && incarnation && (write === 'true' || write === 'false'))
const input = readline.createInterface({ input: process.stdin })
const lines = input[Symbol.asyncIterator]()

async function rpc(fields: readonly (boolean | number | string)[]) {
  process.stdout.write(`${fields.join('\t')}\n`)
  const line = await lines.next()
  assert.ok(!line.done && line.value.length <= 11 << 20)
  return line.value
}

const binding = { incarnation, provider: 'sqlite', tenant: 'demo', workspace: 'docs' }
const worker: Mount.Worker = {
  binding: () => binding,
  async claim(expected, grants) {
    const { tenant, provider, workspace, incarnation } = expected
    const { read, write, maxBytes } = grants
    const fields = ['claim', tenant, provider, workspace, incarnation, !!read, !!write, maxBytes]
    return Number(await rpc(fields))
  },
  async execute(epoch, request) {
    const { bytes, expectedRevision, id, op, path } = request
    const data = Buffer.from(bytes).toString()
    const response = await rpc(['execute', epoch, op, id, path, data, expectedRevision ?? 0])
    if (response === 'uncertain' || response === 'conflict' || response === 'not-found')
      throw new Mount.MountError(response)
    const [revision, value] = response.split('\t')
    assert.ok(value !== undefined)
    return { bytes: Buffer.from(value), revision: Number(revision) }
  },
  supportsCreate: true,
}

const store: Recovery.Store = {
  async compareExchange(options) {
    const { expected, head, id } = options
    const token = await rpc(['save', id, expected ?? 0, Buffer.from(head).toString('hex')])
    if (token === 'uncertain' || token === 'conflict') return { status: token }
    return { status: 'stored', token }
  },
  async load(id) {
    const response = await rpc(['load', id])
    if (response === '0') return null
    const [token, hex] = response.split('\t')
    assert.ok(token && hex !== undefined)
    return { head: Buffer.from(hex, 'hex'), token }
  },
}

try {
  const grants = { maxBytes: 128, read: true, write: write === 'true' }
  await using os = await Os.create({
    mounts: { '/w': { binding, grants, worker } },
    programs: [fs(), sh()],
  })
  const view = os.scope({
    limits: { fuel: 100_000, memoryBytes: 8 << 20 },
    programs: ['fs', 'sh', 'cat', 'printf'],
  })
  for (let step = 0; ; step++) {
    if (step === 256) throw new Os.HostError('limit')
    const result = await view.sh.advance({ job: 'script', source, store })
    if (!result) continue
    const stdout = Buffer.from(result.stdout).toString('hex')
    const stderr = Buffer.from(result.stderr).toString('hex')
    process.stdout.write(`done\t${result.exitCode}\t${stdout}\t${stderr}\n`)
    break
  }
} catch (error) {
  if (!(error instanceof Mount.MountError || error instanceof Os.HostError)) throw error
  process.stdout.write(`error\t${error.code}\n`)
} finally {
  input.close()
  process.stdin.destroy()
}
