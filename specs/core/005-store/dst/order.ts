/** Preserve the next proposed edit across a driver kill and a change of cell host. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as sqlite from 'node:sqlite'
import { Runtime } from '../../../../bindings/ts/dist/index.js'
import { javascript } from '../../../../bindings/ts/dist/tools/index.js'
import * as programs from '../../../../tests/sdk/programs.ts'
import * as Store from './sqlite.ts'

const program = programs.cell()
// Observe the winner, delivery order and input order independently. Never dispatch the edit.
const source = `
  const tasks = [tools.next(0), tools.next(0), tools.next(0)]
  let order = ''
  for (const task of tasks) task.then(v => { order += v })
  const winner = await Promise.race(tasks)
  const values = await Promise.all(tasks)
  await tools.edit(winner + '/' + order + '/' + values.join(''))
`
const permutations = ['ABC', 'ACB', 'BAC', 'BCA', 'CAB', 'CBA'] as const
const id = 'default'

type Reply = { id: number; value: string }
type Cut = { cursor: number; journal: readonly Reply[]; snapshot: string }
type Run = { replies: readonly Reply[]; snapshot?: Uint8Array }
type Schedule = { cursor: number; host: string; order: string }
type Stop = { edit?: string; ids: readonly number[]; snapshot?: Uint8Array }

function native(options: Run): Stop {
  const { snapshot, replies } = options
  const start = snapshot ? { thaw: Buffer.from(snapshot).toString('base64') } : { source }
  const lines = [start, ...replies.map(r => ({ call: r.id, value: r.value, failed: false }))]
  const input = lines.map(line => JSON.stringify({ id, ...line, snapshot: true }) + '\n').join('')
  const run = child.spawnSync(program, {
    input, encoding: 'utf8', maxBuffer: 16 << 20, timeout: 10_000,
  })
  assert.ifError(run.error)
  assert.equal(run.status, 0, run.stderr)
  assert.equal(run.stderr, '')
  const reports = run.stdout.trim().split('\n').map(s => JSON.parse(s))
  assert.equal(reports.length, lines.length)
  const pending = new Set<number>()
  for (const [i, entry] of reports.entries()) {
    assert.equal(entry.status, 0)
    if (i) {
      const reply = replies[i - 1]
      assert.ok(reply)
      assert.ok(pending.delete(reply.id))
    }
    for (const call of entry.report.calls) {
      if (call.tool === 'edit') {
        assert.equal(call.id, 4)
        assert.equal(pending.size, 0)
        return { ids: [4], edit: JSON.parse(call.input) }
      }
      assert.equal(call.tool, 'next')
      assert.equal(call.input, '0')
      pending.add(call.id)
    }
  }
  return { ids: [...pending], snapshot: Buffer.from(reports.at(-1).snapshot, 'base64') }
}

async function drive(host: string, options: Run): Promise<Stop> {
  if (host === 'native') return native(options)
  await using machine = await Runtime.create({ tools: [javascript()] })
  const { snapshot, replies } = options
  const cell = snapshot ? machine.js.restore({ snapshot }) : machine.js.spawn(source)
  try {
    for (const reply of replies) cell.resolve(reply)
    assert.equal(cell.state.status, 'waiting')
    const ids = cell.state.pending.map(c => c.id)
    for (const call of cell.state.pending) {
      assert.equal(call.type, 'tool')
      if (call.name === 'edit') {
        assert.equal(call.id, 4)
        assert.ok(typeof call.input === 'string')
        return { ids, edit: call.input }
      }
      assert.equal(call.name, 'next')
      assert.equal(call.input, 0)
    }
    return { ids, snapshot: cell.snapshot() }
  } finally {
    cell.close()
  }
}

function results(order: string) {
  return [...order].map(value => ({ id: 'ABC'.indexOf(value) + 1, value }))
}

async function checkpoint(file: string, options: Schedule) {
  const { host, cursor, order } = options
  const journal = results(order)
  const stop = await drive(host, { replies: journal.slice(0, cursor) })
  assert.deepEqual(stop.ids, journal.slice(cursor).map(r => r.id).sort())
  assert.ok(stop.snapshot)
  const db = new sqlite.DatabaseSync(file)
  const store = Store.sqlite(db)
  const snapshot = Store.digest(stop.snapshot)
  await store.writeBlock({ id, data: stop.snapshot, digest: snapshot })
  const head = Buffer.from(JSON.stringify({ journal, cursor, snapshot }))
  const write = await store.compareExchange({ id, expected: null, head })
  assert.equal(write.status, 'stored')
  process.kill(process.pid, 'SIGKILL')
}

async function check(file: string, options: Schedule) {
  const { host, cursor, order } = options
  const args = [import.meta.filename, file, host, String(cursor), order]
  const run = child.spawnSync(process.execPath, args, { encoding: 'utf8', timeout: 15_000 })
  assert.ifError(run.error)
  assert.equal(run.signal, 'SIGKILL', run.stderr)
  const db = new sqlite.DatabaseSync(file)
  try {
    const store = Store.sqlite(db)
    const saved = await store.load(id)
    assert.ok(saved)
    const head: Cut = JSON.parse(Buffer.from(saved.head).toString())
    const snapshot = await store.readBlock({ id, digest: head.snapshot })
    const next = host === 'native' ? 'wasm' : 'native'
    const replies = head.journal.slice(head.cursor)
    const exact = await drive(next, { snapshot, replies })
    assert.deepEqual(exact, { ids: [4], edit: `${order[0]}/${order}/ABC` })

    // Plant a driver bug. Every ID still receives the right value, but in a different order.
    const sorted = await drive(next, { snapshot, replies: replies.toSorted((a, b) => a.id - b.id) })
    const shuffled = order.slice(0, cursor) + [...order.slice(cursor)].sort().join('')
    assert.deepEqual(sorted, { ids: [4], edit: `${shuffled[0]}/${shuffled}/ABC` })
    return { changed: sorted.edit !== exact.edit, winner: sorted.edit?.[0] !== exact.edit?.[0] }
  } finally {
    db.close()
  }
}

const [, , file, host, cursor, order] = process.argv
if (file && host && cursor && order) await checkpoint(file, { host, cursor: Number(cursor), order })
else {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'os-order-'))
  try {
    let cases = 0
    let changed = 0
    let winners = 0
    for (const host of ['native', 'wasm']) for (const order of permutations) {
      const uncut = await drive(host, { replies: results(order) })
      assert.deepEqual(uncut, { ids: [4], edit: `${order[0]}/${order}/ABC` })
      for (const cursor of [0, 1, 2]) {
        const result = await check(path.join(dir, `${cases++}.db`), { host, cursor, order })
        if (result.changed) changed++
        if (result.winner) winners++
      }
    }
    // Per direction sorting changes five full orders and three suffixes. Four winners change.
    assert.equal(cases, 36)
    assert.equal(changed, 16)
    assert.equal(winners, 8)
    process.stdout.write(JSON.stringify({ cases, changed, winners }) + '\n')
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}
