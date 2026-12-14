/** Exchange suspended pipeline heads between fresh SDK example processes. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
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

function run(host: (typeof hosts)[number], head?: Buffer) {
  const action = head ? 'resume' : 'create'
  const result = child.spawnSync(host.command, [...host.args, action], {
    cwd: host.cwd,
    input: head ?? Buffer.alloc(0),
    maxBuffer: 2 << 20,
    timeout: 10_000,
  })
  assert.ifError(result.error)
  const context = `${host.name} ${action}: ${result.stderr.toString()}`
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
  process.stdout.write(JSON.stringify({ pairs }) + '\n')
}

compare()
