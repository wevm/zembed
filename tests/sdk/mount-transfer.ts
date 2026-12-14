/** Cut a host at SQLite publication and recover its effect through each SDK. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as readline from 'node:readline'
import { DatabaseSync } from 'node:sqlite'
import { binding, worker } from '../../bindings/ts/examples/worker.js'
import type { Mount } from '../../bindings/ts/src/index.js'

const programs = {
  rust: ['target/debug/examples/mount_transfer'],
  ts: [
    process.execPath,
    '--import',
    './bindings/ts/scripts/resolve.ts',
    'tests/sdk/mount-transfer-child.ts',
  ],
  zig: ['zig-out/bin/mount-transfer'],
} as const
type Sdk = keyof typeof programs
const hosts = Object.keys(programs) as Sdk[]
const grants = { maxBytes: 16, read: true, write: true }

// The pipe carries only the ASCII fields of this fixture. Check every field before dispatch.
async function drive(sdk: Sdk, options: { cut: boolean; workspace: Mount.Worker }) {
  const { cut, workspace } = options
  const [program, ...args] = programs[sdk]
  const proc = child.spawn(program, args, { stdio: ['pipe', 'pipe', 'inherit'], timeout: 30_000 })
  const closed = once(proc, 'close')
  const output = readline.createInterface({ input: proc.stdout })
  const lines = output[Symbol.asyncIterator]()
  async function receive(expected: string) {
    const frame = await lines.next()
    assert.ok(!frame.done)
    assert.equal(frame.value, expected, `${sdk} expected ${expected}`)
    return frame.value.split('\t')
  }
  async function claim(write: boolean) {
    await receive(`claim\tdemo\tsqlite\tdocs\tfirst\ttrue\t${write}\t16`)
    const epoch = await workspace.claim(binding, { ...grants, write })
    proc.stdin.write(`${epoch}\n`)
    return epoch
  }
  async function execute(epoch: number, expected: string) {
    const fields = await receive(`execute\t${epoch}\t${expected}`)
    const [, owner, op, id, path, data] = fields
    assert.ok(op === 'append' || op === 'read')
    assert.ok(id)
    assert.ok(path)
    assert.ok(data !== undefined)
    return workspace.execute(Number(owner), { bytes: Buffer.from(data), id, op, path })
  }
  function respond(reply: Mount.Reply) {
    proc.stdin.write(`${reply.revision}\t${Buffer.from(reply.bytes).toString()}\n`)
  }
  try {
    const epoch = await claim(true)
    const saved = await execute(epoch, 'append\tb\t/w/log\tAB')
    assert.equal(saved.revision, 1)
    assert.equal(Buffer.from(saved.bytes).toString(), 'AB')
    if (cut) {
      // The worker committed the receipt. Never send a single byte of it to this owner.
      assert.ok(proc.kill('SIGKILL'))
    } else {
      respond(saved)
      respond(await execute(epoch, 'read\tread\t/w/log\t'))
      await claim(false)
      // A read-only append must not reach the pipe, even for a saved effect.
      await receive('done\t1\tAB\t2\tABC\tdenied')
    }
    assert.ok((await lines.next()).done)
    assert.deepEqual(await closed, cut ? [null, 'SIGKILL'] : [0, null])
  } finally {
    output.close()
    if (proc.exitCode === null && proc.signalCode === null) proc.kill('SIGKILL')
    await closed
  }
}

async function transfer(from: Sdk, to: Sdk) {
  const db = new DatabaseSync(':memory:')
  try {
    const published: string[] = []
    const workspace = worker(db, (point, id) => {
      if (point === 'published') published.push(id)
    })
    await drive(from, { cut: true, workspace })
    assert.deepEqual(published, ['b'])
    const peer = await workspace.claim(binding, grants)
    await workspace.execute(peer, { bytes: Buffer.from('C'), id: 'c', op: 'append', path: '/w/log' })
    await drive(to, { cut: false, workspace })
    assert.deepEqual(published, ['b', 'c', 'read'])
    const rows = db.prepare('SELECT path, hex(bytes), revision FROM files').all()
    assert.deepEqual(rows.map(row => Object.values(row)), [['/w/log', '414243', 2]])
    process.stdout.write(`${from} -> ${to}: saved AB@1, current ABC@2, denied\n`)
  } finally {
    db.close()
  }
}

for (const from of hosts) for (const to of hosts) await transfer(from, to)
