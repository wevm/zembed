/**
 * Drive a real cell across an edit, a peer commit and the death of its SQLite host.
 * A seed enumerates one schedule. No guest has access to the journal or the database.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Runtime } from '../../../../bindings/ts/dist/index.js'
import { javascript } from '../../../../bindings/ts/dist/tools/index.js'
import * as programs from '../../../../tests/sdk/programs.ts'

const program = programs.cell()
// The edit replaces just the A. An earlier B survives. A later B invalidates the edit.
const source = `
  const { version, data } = await tools.readVersioned('/w/log')
  text(await tools.commitIfVersion({ version, data: data.replace('A', 'X') }))`
const peers = ['before', 'delivery', 'commit', 'revert'] as const
const cuts = ['intent', 'write', 'receipt'] as const
const hosts = [true, false]
const plans = [
  ...hosts.flatMap(native =>
    cuts.flatMap(cut => peers.map(peer => ({ cut, native, peer }))),
  ),
  // The first edit would succeed at the current version. Only the epoch can stop it.
  ...hosts.map(native => ({ cut: 'takeover', native, peer: 'before' }) as const),
]

function schedule(seed: number) {
  const plan = plans[seed]
  assert.ok(plan)
  return plan
}

type Observation = { data: string; version: number }
type Schedule = ReturnType<typeof schedule>

function native(lines: readonly object[]) {
  const input = lines.map(line => JSON.stringify({ id: 'job', ...line }) + '\n').join('')
  const result = child.execFileSync(program, {
    encoding: 'utf8', input, maxBuffer: 16 << 20, timeout: 10_000,
  })
  const replies = result.trim().split('\n').map(line => JSON.parse(line))
  assert.equal(replies.length, lines.length)
  return replies
}

async function prepare(view: Observation, useNative: boolean) {
  const data = view.data === 'A' ? 'X' : 'XB'
  const input = { version: view.version, data }
  const call = { id: 2, input, name: 'commitIfVersion', type: 'tool' } as const
  if (useNative) {
    const [read, edit] = native([
      { source },
      { call: 1, snapshot: true, value: view, failed: false },
    ])
    assert.deepEqual(read.report.calls, [{ id: 1, input: '"/w/log"', tool: 'readVersioned' }])
    assert.equal(edit.status, 0)
    assert.deepEqual(edit.report.calls, [{ id: 2, input: JSON.stringify(input), tool: call.name }])
    return {
      input: JSON.parse(edit.report.calls[0].input) as Observation,
      snapshot: Buffer.from(edit.snapshot, 'base64'),
    }
  }

  await using machine = await Runtime.create({ tools: [javascript()] })
  const cell = machine.js.spawn(source, { id: 'edit' })
  try {
    assert.deepEqual(cell.state.pending, [
      { id: 1, input: '/w/log', name: 'readVersioned', operationId: 'edit/1', type: 'tool' },
    ])
    const state = cell.resolve({ id: 1, value: view })
    assert.deepEqual(state.events, [{ ...call, operationId: 'edit/2' }])
    const event = state.events[0]
    assert.equal(event?.type, 'tool')
    return { input: event.input as Observation, snapshot: cell.snapshot() }
  } finally {
    cell.close()
  }
}

async function interrupt(file: string, plan: Schedule) {
  const db = new DatabaseSync(file)
  db.exec(`CREATE TABLE volume(data TEXT, version INTEGER);
           INSERT INTO volume VALUES ('A', 1);
           CREATE TABLE owner(epoch INTEGER);
           INSERT INTO owner VALUES (1);
           CREATE TABLE intent(snapshot BLOB, input TEXT, reply TEXT);
           CREATE TABLE dispatch(id INTEGER);`)
  const peer = new DatabaseSync(file)
  const epoch = db.prepare('SELECT epoch FROM owner').get()?.epoch
  assert.equal(epoch, 1)
  const append = peer.prepare("UPDATE volume SET data=data||'B', version=version+1")
  if (plan.peer === 'before') append.run()

  const view = db.prepare('SELECT * FROM volume').get()
  assert.ok(view && typeof view.data === 'string' && typeof view.version === 'number')
  if (plan.peer === 'delivery') append.run()
  const edit = await prepare({ data: view.data, version: view.version }, plan.native)
  if (plan.peer === 'commit' || plan.peer === 'revert') append.run()
  if (plan.peer === 'revert') peer.exec("UPDATE volume SET data='A', version=version+1")

  const intent = db.prepare('INSERT INTO intent VALUES (?, ?, NULL)')
  intent.run(edit.snapshot, JSON.stringify(edit.input))
  if (plan.cut === 'takeover') peer.exec('UPDATE owner SET epoch=epoch+1')
  peer.close()

  const dispatch = db.prepare('INSERT INTO dispatch SELECT 2 FROM owner WHERE epoch=?')
  if (plan.cut !== 'intent' && dispatch.run(epoch).changes === 1) {
    const update = db.prepare('UPDATE volume SET data=?, version=version+1 WHERE version=?')
    const result = update.run(edit.input.data, edit.input.version)
    if (plan.cut === 'receipt') {
      const reply = result.changes === 1 ? 'committed' : 'conflict'
      db.prepare('UPDATE intent SET reply=?').run(reply)
    }
  }
  process.kill(process.pid, 'SIGKILL')
}

async function recover(db: DatabaseSync, plan: Schedule) {
  const saved = db.prepare('SELECT * FROM intent').get()
  assert.ok(saved && saved.snapshot instanceof Uint8Array && typeof saved.input === 'string')
  const value = saved.reply ?? 'uncertain:2'
  assert.ok(typeof value === 'string')
  const output = [{ type: 'text', text: value }]
  if (!plan.native) {
    const [waiting, done] = native([
      { thaw: Buffer.from(saved.snapshot).toString('base64') },
      { call: 2, value, failed: false },
    ])
    assert.equal(waiting.status, 0)
    assert.deepEqual(waiting.report.calls, [{ id: 2, input: saved.input, tool: 'commitIfVersion' }])
    // The Wasm SDK requests ordered events. The native driver must preserve that choice.
    assert.deepEqual(done, { status: 1, report: { calls: [], order: 'o', output } })
  } else {
    await using machine = await Runtime.create({ tools: [javascript()] })
    const cell = machine.js.restore({ snapshot: saved.snapshot })
    try {
      assert.deepEqual(cell.state.events, [])
      assert.deepEqual(cell.state.pending, [
        { id: 2, input: JSON.parse(saved.input), name: 'commitIfVersion', type: 'tool' },
      ])
      const state = cell.resolve({ id: 2, value })
      assert.equal(state.status, 'ok')
      assert.deepEqual(state.events, output)
      assert.deepEqual(state.pending, [])
    } finally {
      cell.close()
    }
  }
  return value
}

async function check(seed: number) {
  const plan = schedule(seed)
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zembed-volume-'))
  const file = path.join(dir, 'worker.db')
  try {
    const run = child.spawnSync(process.execPath, [import.meta.filename, String(seed), file], {
      encoding: 'utf8', timeout: 15_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, 'SIGKILL', run.stderr)
    const db = new DatabaseSync(file)
    try {
      const reply = await recover(db, plan)
      const status = plan.peer === 'before' ? 'committed' : 'conflict'
      assert.equal(reply, plan.cut === 'receipt' ? status : 'uncertain:2')
      const dispatches = db.prepare('SELECT id FROM dispatch').all().map(row => row.id)
      const sent = plan.cut === 'write' || plan.cut === 'receipt'
      assert.deepEqual(dispatches, sent ? [2] : [])

      // A revert restores A but advances twice. Only a fresh read can publish XB at v3.
      const row = db.prepare('SELECT data, version FROM volume').get()
      const published = plan.peer === 'before' && sent
      const expected = plan.peer === 'revert' ? ['A', 3] : ['AB', 2]
      assert.deepEqual([row?.data, row?.version], published ? ['XB', 3] : expected)
    } finally {
      db.close()
    }
  } catch (cause) {
    throw new Error(`Seed ${seed}: ${JSON.stringify(plan)}`, { cause })
  } finally {
    fs.rmSync(dir, { force: true, recursive: true })
  }
}

const [, , seed, file] = process.argv
if (file) await interrupt(file, schedule(Number(seed)))
else if (seed !== undefined) await check(Number(seed))
else {
  for (const i of plans.keys()) await check(i)
  process.stdout.write(`Volume: ${plans.length} crash schedules across native and Wasm cells.\n`)
}
