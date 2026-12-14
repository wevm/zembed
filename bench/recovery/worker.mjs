/** @module Run one half of a process restart over durable SQLite compare-and-swap writes. */
import * as assert from 'node:assert/strict'
import * as ffi from 'node:ffi'
import * as fs from 'node:fs'
import * as sqlite from 'node:sqlite'

const [, , file, path, phase, count] = process.argv
const capacity = 50 << 10
const empty = Buffer.alloc(0)
const corpus = fs.readFileSync('../../LICENSE-APACHE')
const jobs = Array.from({ length: Number(count) }, (_, i) => ({
  id: `machine${i}`,
  input: corpus.subarray(i * 128, i * 128 + 4096),
}))
assert.ok(jobs.every(job => job.input.length === 4096))

function bridge() {
  if (file.endsWith('.so')) {
    const library = ffi.dlopen(file, {
      recovery_run: { arguments: ['pointer', 'u32', 'u32', 'u32', 'u32', 'u32'], return: 'u32' },
    })
    const buffer = Buffer.alloc(capacity)
    return { bytes: () => buffer, run: library.functions.recovery_run.bind(null, buffer) }
  }
  const module = new WebAssembly.Module(fs.readFileSync(file))
  const vm = new WebAssembly.Instance(module).exports
  const ptr = vm.recovery_buffer()
  return {
    bytes: () => Buffer.from(vm.memory.buffer, ptr, capacity),
    run: vm.recovery_run.bind(null, ptr),
  }
}

const alternative = file.endsWith('.mjs') ? await import(file) : null
const vm = alternative ? null : bridge()
const db = new sqlite.DatabaseSync(path)
db.exec('PRAGMA synchronous=FULL')
if (phase === 'save') {
  db.exec(`PRAGMA journal_mode=WAL;
    CREATE TABLE heads(id TEXT PRIMARY KEY, token INTEGER NOT NULL, head BLOB NOT NULL)`)
}
assert.equal(db.prepare('PRAGMA journal_mode').get().journal_mode, 'wal')
assert.equal(db.prepare('PRAGMA synchronous').get().synchronous, 2)
const insert = db.prepare('INSERT INTO heads VALUES (?, 1, ?)')
const update = db.prepare('UPDATE heads SET head=?, token=token+1 WHERE id=? AND token=?')
const read = db.prepare('SELECT head, token FROM heads WHERE id=?')

function execute(job) {
  const { id, input } = job
  const restoring = phase === 'resume'
  let { head, token } = restoring ? read.get(id) : { head: empty, token: 0 }
  const initial = token
  assert.equal(initial, restoring ? 5 : 0)
  function propose(op, stdin) {
    if (alternative) return alternative.transition(op, { head, id, stdin })
    const buffer = vm.bytes()
    buffer.fill(0, 0, 128)
    buffer.write(id)
    if (op === 9 || op === 6) buffer.write('copy', 64)
    assert.ok(head.length + stdin.length <= capacity - 128)
    buffer.set(head, 128)
    buffer.set(stdin, 128 + head.length)
    const status = vm.run(op, head.length, stdin.length, 100000, 3)
    assert.equal(status, 0, `${id}: op ${op} returned ${status}`)
    const out = vm.bytes()
    const size = out.readUInt32LE()
    assert.ok(size > 0 && size <= capacity - 4)
    return Buffer.from(out.subarray(4, size + 4))
  }
  function call(op) {
    const result = propose(op, op === 9 ? input : empty)
    if (op === 6) return result
    const wrote = token ? update.run(result, id, token) : insert.run(id, result)
    assert.equal(wrote.changes, 1)
    token++
    head = result
  }
  if (!restoring) {
    for (const op of [0, 9, 2, 3, 4]) call(op)
  } else {
    call(5)
    for (let step = 1; step <= 12; step++) {
      if (step > 1) {
        call(2)
        call(3)
      }
      const receipt = call(6)
      assert.equal(receipt[0], Number(step === 12))
      assert.equal(receipt.readUInt32LE(1), step)
      // A blocked one-byte read wakes on the fifth poll. The rest lands on poll nine.
      const prefix = [0, 0, 0, 0, 1, 1, 1, 1, 4096, 4096, 4096, 4096]
      if (!file.includes('/copy.') || step === 12) {
        assert.ok(receipt.subarray(5).equals(input.subarray(0, prefix[step - 1])))
      }
    }
  }
  return token - initial
}

const cpu = process.cpuUsage()
const start = process.hrtime.bigint()
let writes = 0
for (const job of jobs) writes += execute(job)
const wallMs = Number(process.hrtime.bigint() - start) / 1e6
const elapsed = process.cpuUsage(cpu)
const cpuMs = (elapsed.user + elapsed.system) / 1000
const peakBytes = process.resourceUsage().maxRSS * 1024
// Reject comparisons if either participant changes its checkpoint cadence.
assert.equal(writes, jobs.length * (phase === 'save' ? 5 : 23))
const totals = db.prepare('SELECT count(*) AS n, sum(length(head)) AS bytes FROM heads').get()
assert.equal(totals.n, jobs.length)
db.close()
const dbBytes = fs.statSync(path).size
process.stdout.write(JSON.stringify({
  wallMs, cpuMs, peakBytes, writes, retained: totals.bytes, dbBytes,
}))
