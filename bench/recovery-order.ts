/**
 * Compare one ordered batch per fresh Node process with staged SDK Wasm images.
 * Run `taskset -c 2 node bench/recovery-order.ts 30` on an idle Linux host.
 * CPU and elapsed time exclude imports. Peak RSS includes Node and imports.
 * The cut replaces both the VM and owner in process. Neither store touches disk.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as v8 from 'node:v8'
import type { Batch, Owner, Store } from '../bindings/ts/src/Recovery.ts'

const variant = process.argv[2]
if (variant !== 'stored' && variant !== 'direct') {
  const rounds = Number(variant ?? 30)
  assert.ok(Number.isSafeInteger(rounds) && rounds > 0)
  const affinity = fs.readFileSync('/proc/self/status', 'utf8').match(/Cpus_allowed_list:\s*(\S+)/)
  console.log(JSON.stringify({ node: process.version, affinity: affinity?.[1], rounds }))
  const samples = { direct: [], stored: [] } as Record<'direct' | 'stored', Metrics[]>
  const order = ['stored', 'direct'] as const
  for (let i = 0; i < rounds; i++) {
    for (const name of i % 2 ? order.toReversed() : order) {
      const data = child.execFileSync(process.execPath, [import.meta.filename, name], {
        encoding: 'utf8', timeout: 15_000,
      })
      const sample: Metrics = JSON.parse(data)
      samples[name].push(sample)
      console.log(JSON.stringify({ i, name, ...sample }))
    }
  }
  for (const name of order) {
    const median = (key: keyof Metrics) => {
      const sorted = samples[name].map(row => row[key]).sort((a, b) => a - b)
      return (sorted[Math.floor((rounds - 1) / 2)]! + sorted[Math.floor(rounds / 2)]!) / 2
    }
    console.log(JSON.stringify({ name, median: {
      cpuMs: median('cpuMs'), wallMs: median('wallMs'), rssKiB: median('rssKiB'),
    } }))
  }
  process.exit(0)
}

type Metrics = { cpuMs: number; rssKiB: number; wallMs: number }
type Journal = Pick<Owner,
  'acceptBatch' | 'advanceBatch' | 'checkpointBatch' | 'getBatch' | 'recordReply'>

await import('../bindings/ts/scripts/resolve.ts')
const { Os, Recovery } = await import('../bindings/ts/src/index.ts')
const { javascript } = await import('../bindings/ts/src/programs/index.ts')

// Match specs/core/005-store/dst/order.ts. The suffix BA detects sorting on restore.
const source = `
  const tasks = [tools.next(0), tools.next(0), tools.next(0)]
  let order = ''
  for (const task of tasks) task.then(v => { order += v })
  const winner = await Promise.race(tasks)
  const values = await Promise.all(tasks)
  await tools.edit(winner + '/' + order + '/' + values.join(''))
`
const id = 'copy'
const calls = [1, 2, 3].map(call => ({ arguments: Uint8Array.of(48), call, tool: 'next' }))
const waits = calls.map(entry => ({ id: entry.call, input: 0, name: 'next', type: 'tool' }))
const replies = [3, 2, 1].map(call => ({ call, reply: Uint8Array.of(64 + call) }))

// The direct control trusts local V8 bytes, not a portable format or a policy validator.
// Serialize complete heads without padding. The CAS token fences every write and takeover.
async function direct(store: Store, takeover: boolean): Promise<Journal> {
  const key = 'default'
  const saved = takeover ? await store.load(key) : null
  if (takeover) assert.ok(saved)
  let token = saved?.token ?? null
  let head = saved?.head ?? new Uint8Array()
  async function publish(batch: Batch | null) {
    const bytes = new Uint8Array(v8.serialize({ id, batch }))
    const result = await store.compareExchange({ expected: token, head: bytes.slice(), id: key })
    assert.equal(result.status, 'stored')
    token = result.token
    head = bytes
  }
  function read(): Batch {
    const row = v8.deserialize(head)
    assert.equal(row.id, id)
    assert.ok(row.batch)
    return row.batch
  }
  async function fence() {
    const row = await store.load(key)
    assert.equal(row?.token, token)
    assert.deepEqual(row?.head, head)
    return read()
  }
  await publish(saved ? read() : null)
  return {
    async checkpointBatch(request) {
      assert.equal(request.id, id)
      assert.equal(v8.deserialize(head).batch, null)
      const { calls, snapshot } = request
      await publish({ calls, cursor: 0, fuel: 0, phase: 'intent', replies: [], snapshot })
    },
    async acceptBatch(request) {
      const batch = await fence()
      assert.equal(batch.phase, 'intent')
      assert.deepEqual(request, { id, calls: batch.calls, snapshot: batch.snapshot })
      await publish({ ...batch, fuel: batch.calls.length, phase: 'uncertain' })
    },
    async recordReply(request) {
      const batch = read()
      const { call, reply } = request
      assert.equal(request.id, id)
      assert.equal(batch.phase, 'uncertain')
      assert.ok(!takeover && batch.calls.some(entry => entry.call === call))
      assert.ok(!batch.replies.some(entry => entry.call === call))
      const replies = [...batch.replies, { call, reply }]
      const phase = replies.length === batch.calls.length ? 'recorded' : 'uncertain'
      await publish({ ...batch, phase, replies })
    },
    async getBatch(job) {
      assert.equal(job, id)
      return fence()
    },
    async advanceBatch(request) {
      const batch = read()
      assert.equal(request.id, id)
      assert.equal(batch.phase, 'recorded')
      assert.equal(batch.replies[batch.cursor]?.call, request.call)
      await publish({ ...batch, cursor: batch.cursor + 1, snapshot: request.snapshot })
    },
  }
}

async function drive(store: Store, takeover: boolean) {
  const options = { grants: 16, store } as const
  const owner = await (async () => {
    if (variant === 'direct') return direct(store, takeover)
    if (takeover) return Os.restoreStored({ ...options, takeover })
    return Os.createStored(options)
  })()
  const saved = takeover ? await owner.getBatch(id) : undefined
  await using vm = await Os.create({ programs: [javascript()] })
  const cell = saved ? vm.js.restore({ snapshot: saved.snapshot }) : vm.js.spawn({ source })
  try {
    assert.deepEqual(cell.state.pending, saved ? waits.slice(0, 2) : waits)
    if (!saved) {
      const request = { calls, id, snapshot: cell.snapshot() }
      await owner.checkpointBatch(request)
      await owner.acceptBatch(request)
      for (const reply of replies) await owner.recordReply({ id, ...reply })
    }
    const batch = saved ?? await owner.getBatch(id)
    assert.equal(batch.phase, 'recorded')
    assert.equal(batch.fuel, 3)
    assert.equal(batch.cursor, takeover ? 1 : 0)
    assert.deepEqual(batch.calls, calls)
    assert.deepEqual(batch.replies, replies)
    for (const entry of batch.replies.slice(batch.cursor, takeover ? 3 : 1)) {
      const { call, reply } = entry
      cell.resolve({ id: call, value: new TextDecoder().decode(reply) })
      await owner.advanceBatch({ call, id, snapshot: cell.snapshot() })
    }
    if (!takeover) return
    assert.deepEqual(cell.state.pending, [
      { id: 4, input: 'C/CBA/ABC', name: 'edit', type: 'tool' },
    ])
    return { edit: cell.state.pending[0]!.input, restoredBytes: batch.snapshot.length }
  } finally {
    cell.close()
  }
}

const reads: number[] = []
const writes: number[] = []
const start = process.cpuUsage()
const before = performance.now()
const memory = Recovery.memory()
const store: Store = {
  async compareExchange(options) {
    const result = await memory.compareExchange(options)
    assert.equal(result.status, 'stored')
    writes.push(options.head.length)
    return result
  },
  async load(key) {
    const row = await memory.load(key)
    assert.ok(row)
    reads.push(row.head.length)
    return row
  },
}
await drive(store, false)
const result = await drive(store, true)
const wallMs = performance.now() - before
const cpu = process.cpuUsage(start)
const rssKiB = process.resourceUsage().maxRSS
assert.equal(writes.length, 10)
assert.equal(reads.length, 4)

// Count distinct staged images for these paths, not repeated reads or TS source bytes.
const images = ['cell', 'fs']
if (variant === 'stored') images.push('recovery', 'recovery-cell')
const wasm = Object.fromEntries(images.map(name => {
  const file = new URL(`../bindings/ts/src/internal/zembed-${name}.wasm`, import.meta.url)
  return [name, fs.statSync(file).size]
}))
const sum = (bytes: readonly number[]) => bytes.reduce((a, b) => a + b, 0)
console.log(JSON.stringify({
  ...result, cpuMs: (cpu.user + cpu.system) / 1000, wallMs, rssKiB,
  reads, readBytes: sum(reads), writes, writeBytes: sum(writes),
  wasm, wasmBytes: sum(Object.values(wasm)),
}))
