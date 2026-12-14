/** Exchange suspended pipeline heads between fresh SDK example processes. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as path from 'node:path'

const root = path.resolve(import.meta.dirname, '../../../..')
const hosts = [
  { name: 'zig', command: 'zig-out/bin/example-recovery', args: [], cwd: root },
  { name: 'rust', command: 'target/debug/examples/recovery', args: [], cwd: root },
  {
    name: 'ts',
    command: process.execPath,
    args: ['--import', './scripts/resolve.ts', 'examples/recovery.ts'],
    cwd: path.join(root, 'bindings/ts'),
  },
] as const

function run(host: (typeof hosts)[number], head?: Buffer, reject = false) {
  const action = head ? 'resume' : 'create'
  const result = child.spawnSync(host.command, [...host.args, action], {
    cwd: host.cwd,
    input: head ?? Buffer.alloc(0),
    maxBuffer: 2 << 20,
    timeout: 10_000,
  })
  assert.ifError(result.error)
  const context = `${host.name} ${action}: ${result.stderr.toString()}`
  if (reject) {
    assert.equal(result.status, 1, context)
    assert.match(result.stderr.toString(), /\bstorage\b/i, context)
    assert.equal(result.stdout.length, 0, context)
    return result.stdout
  }
  assert.equal(result.status, 0, context)
  assert.equal(result.stderr.length, 0, context)
  return result.stdout
}

function compare() {
  let reference: Buffer | undefined
  const pairs: string[] = []
  for (const from of hosts) {
    for (const to of hosts) {
      // Each release has one claimant. Never reuse a head across destinations.
      const pair = `${from.name}->${to.name}`
      const head = run(from)
      assert.ok(head.length > 0, pair)

      // A different fuel ceiling or checkpoint position can still produce the same stdout.
      reference ??= head
      assert.ok(head.equals(reference), `${pair}: checkpoint bytes differ`)

      // Both stages copy their input. A lost or repeated byte changes the raw result.
      assert.deepEqual(run(to, head), Buffer.from('AB'), pair)
      pairs.push(pair)
    }
  }
  assert.equal(new Set(pairs).size, 9)
  // Recompute the checksum so validation reaches the decoder.
  // Reject version 1, network authority, missing cat, a file wait and a foreign utility stage.
  const unsupported = [[39, 49], [176, 7], [176, 2], [201, 6], [211, 2]] as const
  for (const host of hosts) {
    for (const [offset, value] of unsupported) {
      const head = run(host)
      assert.notEqual(head[offset], value)
      head[offset] = value
      crypto.createHash('sha256').update(head.subarray(32)).digest().copy(head)
      run(host, head, true)
    }
  }
  process.stdout.write(JSON.stringify({ pairs, rejected: hosts.length * unsupported.length }) + '\n')
}

compare()
