/** Exchange suspended jobs between fresh SDK example processes. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as os from 'node:os'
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

function run(host: (typeof hosts)[number], suffix: string, head?: Buffer, reject = false) {
  const action = (head ? 'resume' : 'create') + suffix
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

function compare(suffix: string, stdout: string) {
  const cell = suffix === '-js' || suffix === '-lost'
  let reference: Buffer | undefined
  const pairs: string[] = []
  for (const from of hosts) {
    for (const to of hosts) {
      // Each release has one claimant. Never reuse a head across destinations.
      const pair = `${from.name}->${to.name}`
      const head = run(from, suffix)
      assert.ok(head.length > 0, pair)

      // A different fuel ceiling or checkpoint position can still produce the same stdout.
      if (cell) {
        // Each VM draws fresh entropy. Transfer its exact snapshot without normalizing it.
        assert.deepEqual(head.subarray(0, 32), crypto.hash('sha256', head.subarray(32), 'buffer'))
        assert.equal(head.readUInt32LE(172), 1)
        assert.equal(head.readUInt32LE(180), 1)
        assert.equal(head.readUInt32LE(252), 3)
        const end = 256 + head.readUInt32LE(248)
        assert.equal(head.subarray(end).toString(), suffix === '-js' ? '"B"AB' : '"B"')
        assert.equal(head[178], suffix === '-js' ? 4 : 5)
      } else {
        reference ??= head
        assert.ok(head.equals(reference), `${pair}: checkpoint bytes differ`)
      }

      assert.deepEqual(run(to, suffix, head), Buffer.from(stdout), pair)
      pairs.push(pair)
    }
  }
  assert.equal(new Set(pairs).size, 9)
  // Recompute the checksum so validation reaches the decoder.
  // Reject unknown authority, missing grants, a foreign codec and invalid program state.
  const unsupported: [number, number][] = [[39, 49], [176, 32], [176, 2], [177, 15]]
  if (cell) {
    // Corrupt the call, tool padding, snapshot extent, argument extent, charge and phase.
    unsupported.push([180, 0], [194, 65], [251, 1], [252, 0], [172, 0], [178, 1])
    // Replace the B in the JSON string, before the optional two-byte receipt.
    unsupported.push([suffix === '-js' ? -4 : -2, 255])
  } else if (suffix) {
    // One paid reservation cannot also cover the completed interpreter step.
    unsupported.push([180, 0], [172, 0], [178, 2], [177, suffix === '-sh' ? 4 : 8])
  } else unsupported.push([201, 6], [211, 2])
  for (const host of hosts) {
    for (const [position, value] of unsupported) {
      const head = run(host, suffix)
      const offset = position < 0 ? head.length + position : position
      assert.notEqual(head[offset], value)
      if (offset === 177) head[176] = 15
      head[offset] = value
      crypto.createHash('sha256').update(head.subarray(32)).digest().copy(head)
      // Grant the forged decoder so a refusal must come from the mismatched frame.
      const codec = offset === 177 && (value === 4 || value === 8)
      run(host, codec ? (value === 4 ? '-python' : '-sh') : suffix, head, true)
    }
  }
  process.stdout.write(JSON.stringify({ stdout, pairs, rejected: hosts.length * unsupported.length }) + '\n')
}

compare('', 'AB')
compare('-python', '42\n')
compare('-sh', 'hi')
compare('-js', 'AB')
compare('-lost', 'uncertain')

// The writer must still own the machine when the host persists its last complete head.
async function crash(host: (typeof hosts)[number], order: string, cursor: number, file: string) {
  const args = [...host.args, 'crash-order', order, String(cursor)]
  const writer = child.spawn(host.command, args, {
    cwd: host.cwd, timeout: 15_000, killSignal: 'SIGTERM',
  })
  const closed = events.once(writer, 'close')
  const errors: Buffer[] = []
  writer.stderr.on('data', chunk => errors.push(chunk))
  let bytes = Buffer.alloc(0)
  try {
    for await (const chunk of writer.stdout) {
      bytes = Buffer.concat([bytes, chunk])
      assert.ok(bytes.length <= 28 << 10)
      if (bytes.length < 4 || bytes.length < 4 + bytes.readUInt32LE()) continue
      assert.equal(bytes.length, 4 + bytes.readUInt32LE())
      fs.writeFileSync(file, bytes.subarray(4), { flag: 'wx', flush: true })
      assert.ok(writer.kill('SIGKILL'))
      break
    }
  } finally {
    writer.stdin.end()
  }
  assert.deepEqual(await closed, [null, 'SIGKILL'], `${host.name}: ${Buffer.concat(errors)}`)
  assert.equal(errors.length, 0)
  const head = fs.readFileSync(file)
  assert.deepEqual(head.subarray(0, 32), crypto.hash('sha256', head.subarray(32), 'buffer'))
  assert.equal(head.readUInt32LE(172), 3)
  assert.equal(head[177], 32)
  assert.equal(head.readUInt32LE(180), 3)
  assert.equal(head.readUInt32LE(184), cursor)
  assert.equal(head.readUInt32LE(188), 3)
  // Three next(0) descriptors precede the snapshot and three one-byte receipts.
  const start = 196 + 3 * 73 + head.readUInt32LE(192)
  assert.equal(head.length, start + 27)
  for (const [i, value] of [...order].entries()) {
    const offset = start + i * 9
    assert.equal(head.readUInt32LE(offset), 'ABC'.indexOf(value) + 1)
    assert.equal(head.readUInt32LE(offset + 4), 1)
    assert.equal(head[offset + 8], value.charCodeAt(0))
  }
  return head
}

// Extend the two directions in 005-store/dst/order.ts to every distinct SDK pair.
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'recovery-order-'))
try {
  let cases = 0
  for (const from of hosts) for (const to of hosts) {
    if (from === to) continue
    for (const order of ['ABC', 'ACB', 'BAC', 'BCA', 'CAB', 'CBA']) {
      for (const cursor of [0, 1, 2]) {
        const head = await crash(from, order, cursor, path.join(dir, String(cases++)))
        const label = `${from.name}->${to.name} ${order} at ${cursor}`
        assert.equal(run(to, '-order', head).toString(), `${order[0]}/${order}/ABC`, label)
        if (order !== 'CAB' || cursor !== 1) continue
        // Reach the codec with an impossible cursor, charge, call, receipt or length.
        for (const [position, value] of [[184, 4], [172, 2], [269, 1], [-18, 3], [-5, 0]]) {
          const bad = Buffer.from(head)
          const index = position < 0 ? bad.length + position : position
          assert.notEqual(bad[index], value)
          bad[index] = value
          crypto.createHash('sha256').update(bad.subarray(32)).digest().copy(bad)
          run(to, '-order', bad, true)
        }
      }
    }
  }
  assert.equal(cases, 108)
  process.stdout.write(`ordered recovery: ${cases} process kills, 30 malformed heads refused\n`)
} finally {
  fs.rmSync(dir, { recursive: true, force: true })
}
