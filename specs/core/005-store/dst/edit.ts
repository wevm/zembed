/** Two authorized callers edit one private file across a lost SQLite reply. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import type * as Runtime from './Runtime.js'
import * as Store from './sqlite.ts'

type Edit = {
  caller: 'a' | 'b'
  file: { path: string; version: number; startByte: number; endByte: number; whole: boolean }
  newText: string
  oldText: string
  sequence: number
}
type Receipt = {
  input: string
  result: { status: 'committed' | 'conflict'; version: number }
  sequence: number
}
type Head = { root: string; slots: Partial<Record<Edit['caller'], Receipt>>; version: number }

const id = 'default'
const edit: Edit = {
  caller: 'a',
  file: { path: '/work/log', version: 1, startByte: 0, endByte: 1, whole: true },
  newText: 'X', oldText: 'A', sequence: 1,
}

async function stage(store: Runtime.Store, text: string) {
  const data = Buffer.from(text)
  const digest = Store.digest(data)
  await store.writeBlock({ data, digest, id })
  return digest
}

async function load(store: Runtime.Store) {
  const current = await store.load(id)
  assert.ok(current)
  const head: Head = JSON.parse(Buffer.from(current.head).toString())
  const bytes = await store.readBlock({ id, digest: head.root })
  return { head, text: Buffer.from(bytes).toString(), token: current.token }
}

// Each caller owns one slot. The next sequence acknowledges the previous result.
async function submit(store: Runtime.Store, request: Edit & { cut?: string }) {
  const { caller, file, newText, oldText, sequence } = request
  const { head, text, token } = await load(store)
  const saved = head.slots[caller]
  const input = Store.digest(Buffer.from(JSON.stringify([
    id, caller, sequence, 'edit', file.path, file.version,
    file.startByte, file.endByte, file.whole, oldText, newText,
  ])))
  if (saved && sequence === saved.sequence) {
    if (input !== saved.input) return { status: 'mismatch' }
    return saved.result
  }
  if (sequence < (saved?.sequence ?? 0)) return { status: 'retired' }
  if (sequence !== (saved?.sequence ?? 0) + 1) return { status: 'gap' }

  // All fixtures have one exact match at their requested revision.
  const fresh = head.version === file.version
  if (fresh) {
    assert.equal(text, oldText)
    head.root = await stage(store, newText)
    head.version++
  }
  if (request.cut === 'staged') process.kill(process.pid, 'SIGKILL')
  const result: Receipt['result'] = {
    status: fresh ? 'committed' : 'conflict', version: head.version,
  }
  head.slots[caller] = { input, result, sequence }
  const swap = await store.compareExchange({
    id, expected: token, head: Buffer.from(JSON.stringify(head)),
  })
  assert.equal(swap.status, 'stored')
  if (request.cut === 'committed') process.kill(process.pid, 'SIGKILL')
  return result
}

async function check(file: string, cut: string) {
  const db = new DatabaseSync(file)
  try {
    const store = Store.sqlite(db)
    const initial = { root: await stage(store, 'A'), slots: {}, version: 1 }
    const head = Buffer.from(JSON.stringify(initial))
    assert.equal((await store.compareExchange({ id, expected: null, head })).status, 'stored')
  } finally {
    db.close()
  }

  const run = child.spawnSync(process.execPath, [import.meta.filename, file, cut], {
    encoding: 'utf8', timeout: 10_000,
  })
  assert.ifError(run.error)
  assert.equal(run.signal, 'SIGKILL', run.stderr)
  const reopened = new DatabaseSync(file)
  try {
    const store = Store.sqlite(reopened)
    assert.equal((await load(store)).text, cut === 'staged' ? 'A' : 'X')
    let sequence = 1
    if (cut === 'staged') {
      const peer = await submit(store, { ...edit, caller: 'b', sequence: sequence++ })
      assert.deepEqual(peer, { status: 'committed', version: 2 })
    }
    for (const [version, oldText, newText] of [[2, 'X', 'Y'], [3, 'Y', 'A']] as const) {
      const peer = await submit(store, {
        caller: 'b', sequence: sequence++, file: { ...edit.file, version }, oldText, newText,
      })
      assert.deepEqual(peer, { status: 'committed', version: version + 1 })
    }

    // File bytes, revision, token and available comparison proofs cannot identify who wrote X.
    const current = await load(store)
    assert.deepEqual([current.text, current.head.version, current.token], ['A', 4, '4'])
    assert.equal(reopened.prepare("SELECT 1 FROM proofs WHERE parent='1'").get(), undefined)
    const result = await submit(store, edit)
    if (cut === 'staged') assert.deepEqual(result, { status: 'conflict', version: 4 })
    else assert.deepEqual(result, { status: 'committed', version: 2 })
    const after = await load(store)
    assert.deepEqual([after.text, after.head.version], ['A', 4])
    assert.equal(after.token, cut === 'staged' ? '5' : '4')
    assert.deepEqual(await submit(store, edit), result)
    for (const change of [
      { version: 4 }, { path: '/work/other' }, { startByte: 1 }, { endByte: 2 }, { whole: false },
    ]) {
      const retry = await submit(store, { ...edit, file: { ...edit.file, ...change } })
      assert.deepEqual(retry, { status: 'mismatch' })
    }
    assert.deepEqual(await submit(store, { ...edit, newText: 'Z' }), { status: 'mismatch' })
    assert.deepEqual(await submit(store, { ...edit, sequence: 3 }), { status: 'gap' })
    assert.deepEqual(await load(store), after)

    const next = await submit(store, {
      ...edit, file: { ...edit.file, version: 4 }, sequence: 2, newText: 'Z',
    })
    assert.deepEqual(next, { status: 'committed', version: 5 })
    assert.deepEqual(await submit(store, edit), { status: 'retired' })
    assert.equal((await load(store)).text, 'Z')
    process.stdout.write(JSON.stringify({ cut, result }) + '\n')
  } finally {
    reopened.close()
  }
}

const [, , file, cut] = process.argv
if (file && cut) await submit(Store.sqlite(new DatabaseSync(file)), { ...edit, cut })
else {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'os-edit-'))
  try {
    for (const point of ['staged', 'committed']) await check(path.join(dir, point), point)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}
