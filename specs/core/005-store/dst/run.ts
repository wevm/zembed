/** Real SQLite processes, lost replies at creation and update, and competing writers. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import * as util from 'node:util'
import type * as Sandbox from './Sandbox.js'
import * as Store from './sqlite.ts'

const exec = util.promisify(child.execFile)
const id = 'project-42'
const tenant = 'tenant-a'
const initial = { expected: null, head: Buffer.from('owner=A'), id }
const proposed = { expected: '1', head: Buffer.from('owner=A checkpoint=P'), id }
const alternative = { ...proposed, head: Buffer.from('owner=A checkpoint=Q') }
const takeover = Buffer.from('owner=B checkpoint=R')

// A replacement host must select the same machine without a reply from the creator.
function machineId(options: Sandbox.StoredOptions) {
  const { id = 'default' } = options
  if (typeof id !== 'string' || !id || !id.isWellFormed()) throw new Error('invalid-input')
  return id
}

async function worker(file: string, mode: string) {
  const db = new DatabaseSync(file)
  const store = Store.sqlite(db, { tenant })
  const update = mode.endsWith('P') ? proposed : alternative
  const request = mode === 'killCreate' ? { ...initial, id: machineId({ store }) } : update
  const result = await store.compareExchange(request)
  if (mode.startsWith('kill')) {
    assert.equal(result.status, 'stored')
    process.kill(process.pid, 'SIGKILL')
  }
  db.close()
  process.stdout.write(result.status)
}

function loseReply(file: string, mode: string) {
  const run = child.spawnSync(process.execPath, [import.meta.filename, file, mode], {
    timeout: 10_000, encoding: 'utf8',
  })
  assert.ifError(run.error)
  assert.equal(run.signal, 'SIGKILL', run.stderr)
  assert.equal(run.stdout, '')
}

async function lostCreation(file: string) {
  loseReply(file, 'killCreate')
  const db = new DatabaseSync(file)
  try {
    const store = Store.sqlite(db, { tenant })
    const second = { id: machineId({ id, store }), expected: null, head: Buffer.from('owner=B') }
    assert.equal((await store.compareExchange(second)).status, 'stored')

    // The named machine is newer. It must not replace the default as the restore target.
    const target = machineId({ store })
    const current = await store.load(target)
    assert.ok(current)
    assert.ok(initial.head.equals(current.head))
    const duplicate = await store.compareExchange({ ...second, id: 'default' })
    assert.deepEqual(duplicate, { status: 'conflict' })
    assert.deepEqual(await store.load('default'), current)
    assert.equal((await store.load(id))?.token, '1')
    assert.equal(await Store.sqlite(db, { tenant: 'tenant-b' }).load(target), null)
    assert.equal(await Store.sqlite(db).load(target), null)
    assert.throws(() => Store.sqlite(db, { tenant: '' }), /invalid-tenant/)
    return target
  } finally {
    db.close()
  }
}

async function history(file: string, proposal: string) {
  const db = new DatabaseSync(file)
  try {
    const store = Store.sqlite(db, { tenant })
    assert.equal(await store.load(id), null)
    assert.deepEqual(await store.compareExchange(initial), { status: 'stored', token: '1' })
    loseReply(file, `kill${proposal}`)

    const prior = await store.load(id)
    assert.equal(prior?.token, '2')
    const claim = { expected: prior.token, head: takeover, id }
    assert.deepEqual(await store.compareExchange(claim), { status: 'stored', token: '3' })
    const latest = await store.load(id)
    assert.equal(latest?.token, '3')
    assert.ok(takeover.equals(latest.head))
    const result = await store.compareExchange(proposed)
    assert.deepEqual(result, { status: proposal === 'P' ? 'replayed' : 'conflict' })
    assert.deepEqual(await store.load(id), latest)

    // Retire a comparison proof without changing the current head bytes.
    const next = await store.compareExchange({ ...claim, expected: latest.token })
    assert.deepEqual(next, { status: 'stored', token: '4' })
    assert.deepEqual(await store.compareExchange(proposed), { status: 'uncertain' })
    return { latest, verdict: result.status }
  } finally {
    db.close()
  }
}

async function race(file: string, peer: string) {
  const db = new DatabaseSync(file)
  try {
    const store = Store.sqlite(db, { tenant })
    await store.compareExchange(initial)
    const runs = await Promise.all(['P', peer].map(name => exec(
      process.execPath, [import.meta.filename, file, name], { timeout: 10_000 },
    )))
    const states = runs.map(result => result.stdout)
    assert.deepEqual([...states].sort(), [peer === 'P' ? 'replayed' : 'conflict', 'stored'])
    const winner = states[0] === 'stored' || peer === 'P' ? proposed : alternative
    const current = await store.load(id)
    assert.equal(current?.token, '2')
    assert.ok(winner.head.equals(current.head))
    return states
  } finally {
    db.close()
  }
}

async function blocks(file: string) {
  const db = new DatabaseSync(file)
  try {
    const a = Store.sqlite(db, { tenant })
    const b = Store.sqlite(db, { tenant: 'tenant-b' })
    const data = Buffer.from([255, 0, 65])
    const block = { id, digest: Store.digest(data), data }
    await a.writeBlock(block)
    await a.writeBlock(block)
    const copy = await a.readBlock(block)
    copy.fill(0)
    assert.ok(data.equals(await a.readBlock(block)))
    await assert.rejects(a.writeBlock({ ...block, data: Buffer.alloc(3) }), /corrupt-block/)
    await assert.rejects(b.readBlock(block), /missing-block/)
    await assert.rejects(a.readBlock({ ...block, id: 'other' }), /missing-block/)
    assert.deepEqual(await a.compareExchange(initial), { status: 'stored', token: '1' })
    assert.deepEqual(await a.compareExchange(initial), { status: 'replayed' })
    const different = { ...initial, head: Buffer.from('owner=B') }
    assert.deepEqual(await a.compareExchange(different), { status: 'conflict' })
    assert.equal(await b.load(id), null)
    assert.deepEqual(await b.compareExchange(different), { status: 'stored', token: '1' })
    assert.deepEqual(await b.compareExchange(initial), { status: 'conflict' })
    const current = await a.load(id)
    assert.ok(current)
    current.head.fill(0)
    const fresh = await a.load(id)
    assert.ok(fresh)
    assert.ok(initial.head.equals(fresh.head))

    // An insert failure after the head update must roll back both rows.
    db.exec(`CREATE TRIGGER refuse BEFORE INSERT ON proofs
             BEGIN SELECT RAISE(ABORT, 'witness-full'); END`)
    await assert.rejects(a.compareExchange(proposed), /witness-full/)
    assert.deepEqual(await a.load(id), fresh)
    db.exec('DROP TRIGGER refuse')
    assert.deepEqual(await a.compareExchange(alternative), { status: 'stored', token: '2' })

    db.exec('UPDATE blocks SET data=zeroblob(3)')
    assert.equal(db.prepare('PRAGMA integrity_check').get()?.integrity_check, 'ok')
    await assert.rejects(a.readBlock(block), /corrupt-block/)
    await assert.rejects(a.writeBlock(block), /corrupt-block/)
    db.exec('DELETE FROM blocks')
    await assert.rejects(a.readBlock(block), /missing-block/)
  } finally {
    db.close()
  }
}

const [, , file, mode] = process.argv
if (file && mode) await worker(file, mode)
else {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'os-storage-'))
  try {
    const recovered = await lostCreation(path.join(dir, 'create.db'))
    const p = await history(path.join(dir, 'p.db'), 'P')
    const q = await history(path.join(dir, 'q.db'), 'Q')
    assert.deepEqual(p.latest, q.latest)
    const same = await race(path.join(dir, 'same.db'), 'P')
    const different = await race(path.join(dir, 'different.db'), 'Q')
    await blocks(path.join(dir, 'blocks.db'))
    process.stdout.write(JSON.stringify({
      recovered,
      identicalHead: { token: p.latest.token, body: new TextDecoder().decode(p.latest.head) },
      lostReply: [p.verdict, q.verdict], expired: 'uncertain', same, different,
      blocks: 'duplicate, wrong digest, cross-tenant, cross-instance, corruption, loss checked',
    }) + '\n')
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}
