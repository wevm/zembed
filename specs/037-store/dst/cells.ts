/** Recover an actual cell on the other host after a process cut around an append. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Runtime } from '../../../bindings/ts/dist/index.js'
import * as Store from './sqlite.ts'

const source = 'text(await tools.append("B"))'
const id = 'project-42'
const effect = { job: 'run-8', call: 1, provider: 'log-v1', tool: 'append', input: 'B' }
const cuts = ['stale', 'accepted', 'appended', 'replayed', 'recorded'] as const
const pending = [{ id: 1, input: 'B', name: 'append', type: 'tool' }]
const wire = [{ id: 1, input: '"B"', tool: 'append' }]

function native(lines: readonly object[]) {
  const input = lines.map(line => JSON.stringify({ id: effect.job, ...line }) + '\n').join('')
  const text = child.execFileSync('zig-out/bin/zembed-cell', {
    input, encoding: 'utf8', maxBuffer: 16 << 20, timeout: 10_000,
  })
  const replies = text.trim().split('\n').map(line => JSON.parse(line))
  assert.equal(replies.length, lines.length)
  return replies
}

async function capture(start: string) {
  if (start === 'native') {
    const [wait] = native([{ source, snapshot: true }])
    assert.equal(wait.status, 0)
    assert.deepEqual(wait.report.calls, wire)
    return Buffer.from(wait.snapshot, 'base64')
  }
  const cell = (await Runtime.create()).start({ source })
  try {
    assert.deepEqual(cell.state.pending, pending)
    return cell.snapshot()
  } finally {
    cell.close()
  }
}

async function resume(snapshot: Uint8Array, options: { start: string; value: string }) {
  const { start, value } = options
  const output = [{ text: 'appended at 1', type: 'text' }]
  if (start === 'wasm') {
    const [wait, done] = native([
      { thaw: Buffer.from(snapshot).toString('base64') },
      { call: 1, value, failed: false },
    ])
    assert.equal(wait.status, 0)
    assert.deepEqual(wait.report.calls, wire)
    assert.equal(done.status, 1)
    assert.deepEqual(done.report.calls, [])
    assert.deepEqual(done.report.output, output)
    return
  }
  const cell = (await Runtime.create()).restore({ snapshot })
  try {
    assert.deepEqual(cell.state.pending, pending)
    assert.deepEqual(cell.state.events, [])
    const done = cell.resolve({ id: 1, value })
    assert.equal(done.status, 'done')
    assert.deepEqual(done.pending, [])
    assert.deepEqual(done.events, output)
  } finally {
    cell.close()
  }
}

// JSON is an illustrative envelope. The adapter never decodes it.
function bytes(envelope: object) {
  return Buffer.from(JSON.stringify(envelope))
}

async function interrupt(dir: string, options: { start: string; cut: string }) {
  const { start, cut } = options
  const file = path.join(dir, 'store.db')
  const log = path.join(dir, 'log')
  const store = Store.sqlite(new DatabaseSync(file), 'team')
  const data = await capture(start)
  const digest = Store.digest(data)
  await store.writeBlock({ data, digest, id })
  const intent = { digest, effect, owner: 'A', phase: 'intent' }
  const saved = await store.compareExchange({ id, expected: null, head: bytes(intent) })
  assert.equal(saved.status, 'stored')
  const accepted = { ...intent, phase: 'accepted' }
  const request = { id, expected: saved.token, head: bytes(accepted) }

  if (cut === 'stale') {
    const b = Store.sqlite(new DatabaseSync(file), 'team')
    const claim = { ...request, head: bytes({ ...intent, owner: 'B' }) }
    assert.equal((await b.compareExchange(claim)).status, 'stored')
  } else if (cut === 'replayed') {
    // An identical submission already won and sent the append. Its reply never reached the cell.
    const first = Store.sqlite(new DatabaseSync(file), 'team')
    assert.equal((await first.compareExchange(request)).status, 'stored')
    fs.appendFileSync(log, effect.input)
  }

  // This trusted dispatcher only accepts from the exact waiting head. No check-then-send API.
  const admission = await store.compareExchange(request)
  if (admission.status === 'stored') {
    if (cut === 'accepted') process.kill(process.pid, 'SIGKILL')
    const offset = fs.statSync(log).size
    fs.appendFileSync(log, effect.input)
    if (cut === 'appended') process.kill(process.pid, 'SIGKILL')
    const outcome = { ...intent, phase: 'recorded', value: `appended at ${offset}` }
    const reply = { id, expected: admission.token, head: bytes(outcome) }
    assert.equal((await store.compareExchange(reply)).status, 'stored')
  } else assert.equal(admission.status, cut === 'stale' ? 'conflict' : 'replayed')
  process.kill(process.pid, 'SIGKILL')
}

async function check(start: string, cut: string) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'os-cell-'))
  try {
    fs.writeFileSync(path.join(dir, 'log'), 'A')
    const run = child.spawnSync(process.execPath, [import.meta.filename, dir, start, cut], {
      encoding: 'utf8', timeout: 20_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, 'SIGKILL', run.stderr)
    const db = new DatabaseSync(path.join(dir, 'store.db'))
    try {
      const store = Store.sqlite(db, 'team')
      const current = await store.load(id)
      assert.ok(current)
      const state = JSON.parse(new TextDecoder().decode(current.head))
      assert.deepEqual(state.effect, effect)
      const snapshot = await store.readBlock({ id, digest: state.digest })
      const head = bytes({ ...state, owner: 'C' })
      const claim = await store.compareExchange({ id, expected: current.token, head })
      assert.equal(claim.status, 'stored')

      // Recovery consults the journal, never the file, to decide whether a reply exists.
      const delivered = state.phase === 'recorded'
      if (delivered) await resume(snapshot, { start, value: state.value })
      const log = fs.readFileSync(path.join(dir, 'log'), 'utf8')
      assert.equal(delivered, cut === 'recorded')
      assert.equal(log, cut === 'stale' || cut === 'accepted' ? 'A' : 'AB')
      assert.equal(state.owner, cut === 'stale' ? 'B' : 'A')
      if (!delivered) assert.equal(state.phase, cut === 'stale' ? 'intent' : 'accepted')
      const result = delivered ? state.value : 'uncertain'
      const report = { start, cut, log, result, bytes: snapshot.length }
      process.stdout.write(JSON.stringify(report) + '\n')
    } finally {
      db.close()
    }
  } finally {
    fs.rmSync(dir, { force: true, recursive: true })
  }
}

const [, , dir, start, cut] = process.argv
if (dir && start && cut) await interrupt(dir, { start, cut })
else for (const host of ['native', 'wasm']) for (const point of cuts) await check(host, point)
