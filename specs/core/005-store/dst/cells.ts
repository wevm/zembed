/** Recover an actual cell on the other host after a process cut around an append. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import * as util from 'node:util'
import { Runtime } from '../../../../bindings/ts/dist/index.js'
import { javascript } from '../../../../bindings/ts/dist/tools/index.js'
import * as programs from '../../../../tests/sdk/programs.ts'
import type { Store as Storage } from './Runtime.js'
import * as Store from './sqlite.ts'

const program = programs.cell()
const source = `
  const saved = await tools.append('B')
  const current = await tools.read('/w/log')
  text(saved + '/' + current)
`
const id = 'project-42'
const volume = { tenant: 'one', provider: 'local', workspace: 'log', incarnation: 1 }
const mounts = { '/w': volume }
const effect = { job: 'run-8', call: 1, mount: '/w', tool: 'append', input: 'B' }
const cuts = ['stale', 'accepted', 'appended', 'replayed', 'recorded', 'peer'] as const
const pending = [{ id: 1, input: 'B', name: 'append', type: 'tool' }]
const wire = [{ id: 1, input: '"B"', tool: 'append' }]

function native(lines: readonly object[]) {
  const input = lines.map(line => JSON.stringify({ id: effect.job, ...line }) + '\n').join('')
  const text = child.execFileSync(program, {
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
  await using machine = await Runtime.create({ tools: [javascript()] })
  const cell = machine.js.spawn(source, { id: effect.job })
  try {
    assert.deepEqual(cell.state.pending, [{ ...pending[0], operationId: 'run-8/1' }])
    return cell.snapshot()
  } finally {
    cell.close()
  }
}

type Delivery = { start: string; value: string; current: string; expected: string }

async function resume(snapshot: Uint8Array, options: Delivery) {
  const { start, value, current, expected } = options
  const output = [{ text: expected, type: 'text' }]
  if (start === 'wasm') {
    const [wait, read, done] = native([
      { thaw: Buffer.from(snapshot).toString('base64') },
      { call: 1, value, failed: false },
      { call: 2, value: current, failed: false },
    ])
    assert.equal(wait.status, 0)
    assert.deepEqual(wait.report.calls, wire)
    assert.equal(read.status, 0)
    assert.deepEqual(read.report.calls, [{ id: 2, input: '"/w/log"', tool: 'read' }])
    assert.equal(done.status, 1)
    assert.deepEqual(done.report.calls, [])
    assert.deepEqual(done.report.output, output)
    return
  }
  await using machine = await Runtime.create({ tools: [javascript()] })
  const cell = machine.js.restore({ snapshot })
  try {
    assert.deepEqual(cell.state.pending, pending)
    assert.deepEqual(cell.state.events, [])
    const read = cell.resolve({ id: 1, value })
    assert.deepEqual(read.pending, [{ id: 2, input: '/w/log', name: 'read', type: 'tool' }])
    const done = cell.resolve({ id: 2, value: current })
    assert.equal(done.status, 'ok')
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
  const store = Store.sqlite(new DatabaseSync(file))
  const data = await capture(start)
  const digest = Store.digest(data)
  await store.writeBlock({ data, digest, id })
  const intent = { digest, effect, mounts, owner: 'A', phase: 'intent' }
  const saved = await store.compareExchange({ id, expected: null, head: bytes(intent) })
  assert.equal(saved.status, 'stored')
  const accepted = { ...intent, phase: 'accepted' }
  const request = { id, expected: saved.token, head: bytes(accepted) }

  if (cut === 'stale') {
    const b = Store.sqlite(new DatabaseSync(file))
    const claim = { ...request, head: bytes({ ...intent, owner: 'B' }) }
    assert.equal((await b.compareExchange(claim)).status, 'stored')
  } else if (cut === 'replayed') {
    // An identical submission already won and sent the append. Its reply never reached the cell.
    const first = Store.sqlite(new DatabaseSync(file))
    assert.equal((await first.compareExchange(request)).status, 'stored')
    fs.appendFileSync(log, effect.input)
  }

  // This trusted dispatcher only accepts from the exact waiting head. No check-then-send API.
  const admission = await store.compareExchange(request)
  if (admission.status === 'stored') {
    if (cut === 'accepted') process.kill(process.pid, 'SIGKILL')
    fs.appendFileSync(log, effect.input)
    if (cut === 'appended') process.kill(process.pid, 'SIGKILL')
    const outcome = { ...intent, phase: 'recorded', value: fs.readFileSync(log, 'utf8') }
    const reply = { id, expected: admission.token, head: bytes(outcome) }
    assert.equal((await store.compareExchange(reply)).status, 'stored')
  } else assert.equal(admission.status, cut === 'stale' ? 'conflict' : 'replayed')
  process.kill(process.pid, 'SIGKILL')
}

type Mounts = Readonly<Record<string, typeof volume>>
type Head = {
  digest: string
  effect: typeof effect
  mounts: Mounts
  owner: string
} & ({ phase: 'intent' | 'accepted' } | { phase: 'recorded'; value: string })

async function claim(store: Storage, bindings: Mounts) {
  const current = await store.load(id)
  assert.ok(current)
  const state: Head = JSON.parse(new TextDecoder().decode(current.head))
  if (!util.isDeepStrictEqual(state.mounts, bindings)) return null
  assert.deepEqual(state.effect, effect)
  const snapshot = await store.readBlock({ id, digest: state.digest })
  const head = bytes({ ...state, owner: 'C' })
  const result = await store.compareExchange({ id, expected: current.token, head })
  assert.equal(result.status, 'stored')
  return { snapshot, state }
}

async function check(start: string, cut: string) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'os-cell-'))
  try {
    const file = path.join(dir, 'log')
    fs.writeFileSync(file, 'A')
    const run = child.spawnSync(process.execPath, [import.meta.filename, dir, start, cut], {
      encoding: 'utf8', timeout: 20_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, 'SIGKILL', run.stderr)
    const db = new DatabaseSync(path.join(dir, 'store.db'))
    try {
      const store = Store.sqlite(db)
      if (cut === 'peer') {
        const before = await store.load(id)
        assert.equal(await claim(store, {}), null)
        assert.equal(await claim(store, { '/other': volume }), null)
        assert.equal(await claim(store, { ...mounts, '/extra': volume }), null)
        assert.equal(await claim(store, { '/w': { ...volume, tenant: 'other' } }), null)
        assert.equal(await claim(store, { '/w': { ...volume, incarnation: 2 } }), null)
        assert.deepEqual(await store.load(id), before)
        fs.appendFileSync(file, 'C')
      }
      const restored = await claim(store, mounts)
      assert.ok(restored)
      const { snapshot, state } = restored

      // Recovery consults the journal, never the file, to decide whether a reply exists.
      const delivered = state.phase === 'recorded'
      assert.equal(delivered, cut === 'recorded' || cut === 'peer')
      if (delivered) await resume(snapshot, {
        start, value: state.value, current: fs.readFileSync(file, 'utf8'),
        expected: cut === 'peer' ? 'AB/ABC' : 'AB/AB',
      })
      const log = fs.readFileSync(file, 'utf8')
      if (cut === 'peer') assert.equal(log, 'ABC')
      else assert.equal(log, cut === 'stale' || cut === 'accepted' ? 'A' : 'AB')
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
