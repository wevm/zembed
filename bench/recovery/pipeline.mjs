/** @module A SQLite worker's independent two-stage pipeline with V8 checkpoints. */
import * as assert from 'node:assert/strict'
import * as crypto from 'node:crypto'
import * as v8 from 'node:v8'

const digest = bytes => crypto.hash('sha256', bytes, 'buffer')

// The producer and consumer alternate until the producer exits. A blocked read
// wakes on the next write. The first downstream read requests a single byte.
function poll(job) {
  if (!job.source) {
    job.source = 'read'
    job.sink = 'read'
    job.pipe = Buffer.alloc(0)
    job.stdout = Buffer.alloc(0)
    job.turn = 'source'
    return
  }
  if (job.sink === 'done') {
    job.phase = 'done'
    return
  }
  const stage = job.turn
  const source = stage === 'source'
  job.turn = source || job.source === 'done' ? 'sink' : 'source'
  const from = source ? 'stdin' : 'pipe'
  const to = source ? 'pipe' : 'stdout'
  if (job[stage] === 'blocked') {
    job.sink = job.pipe.subarray(0, 1)
    job.pipe = job.pipe.subarray(1)
  }
  if (job[stage] === 'read') {
    if (!job[from].length) {
      if (source || job.source === 'done') job[stage] = 'exit'
      else job.sink = 'blocked'
      return
    }
    const n = !source && !job.stdout.length ? 1 : job[from].length
    job[stage] = job[from].subarray(0, n)
    job[from] = job[from].subarray(n)
  } else if (job[stage] === 'exit') {
    job[stage] = 'done'
  } else {
    job[to] = Buffer.concat([job[to], job[stage]])
    job[stage] = 'read'
  }
}

/** Return a head proposal or an inspection. The worker commits proposals by token. */
export function transition(op, options) {
  const { head, id, stdin } = options
  const body = head.subarray(32)
  if (op !== 0) assert.ok(digest(body).equals(head.subarray(0, 32)))
  const job = op === 0 ? { id, phase: 'new', fuel: 0 } : v8.deserialize(body)
  assert.equal(job.id, id)
  if (op === 6) {
    assert.ok(['ready', 'done'].includes(job.phase))
    const receipt = Buffer.alloc(5)
    receipt[0] = Number(job.phase === 'done')
    receipt.writeUInt32LE(job.fuel, 1)
    return Buffer.concat([receipt, job.stdout])
  }
  if (op === 9) {
    assert.equal(job.phase, 'new')
    job.stdin = stdin
    job.phase = 'ready'
  } else if (op === 2) {
    assert.equal(job.phase, 'ready')
    assert.ok(job.fuel < 100000)
    job.fuel++
    job.phase = 'reserved'
  } else if (op === 3) {
    assert.equal(job.phase, 'reserved')
    job.phase = 'ready'
    poll(job)
  } else if (op === 4) {
    assert.equal(job.phase, 'ready')
    job.phase = 'suspended'
  } else if (op === 5) {
    assert.equal(job.phase, 'suspended')
    job.phase = 'ready'
  } else assert.equal(op, 0)
  const bytes = v8.serialize(job)
  return Buffer.concat([digest(bytes), bytes])
}
