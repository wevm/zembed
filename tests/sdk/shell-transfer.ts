/** Transfer raw shell checkpoints and SQLite receipts across all ordered SDK pairs. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as readline from 'node:readline'
import { DatabaseSync } from 'node:sqlite'
import { binding, worker } from '../../bindings/ts/examples/worker.js'
import { Mount } from '../../bindings/ts/src/index.js'

const programs = {
  rust: ['target/debug/examples/shell_transfer'],
  ts: [
    process.execPath,
    '--import',
    './bindings/ts/scripts/resolve.ts',
    'tests/sdk/shell-transfer-child.ts',
  ],
  zig: ['zig-out/bin/shell-transfer'],
} as const
type Sdk = keyof typeof programs
const hosts = Object.keys(programs) as Sdk[]
const grants = { maxBytes: 128, read: true, write: true }
const path = '/w/log'
const append = 'printf AB >> /w/log'
const create = 'printf AB > /w/log'
const empty = "printf '' > /w/log"
const script = 'x=AB; printf %s "$x" >> /w/log || printf BAD; cat /w/log | cat; printf %s "$x"'

function fixture(db: DatabaseSync, interrupt = false) {
  db.exec('CREATE TABLE heads(job TEXT PRIMARY KEY, token INTEGER, head BLOB)')
  const published: string[] = []
  const trace: string[] = []
  const workspace = worker(db, (point, id) => {
    if (point === 'published') published.push(id)
    if (interrupt && point === 'intent') {
      interrupt = false
      throw new Mount.MountError('uncertain')
    }
  })
  return {
    db,
    published,
    trace,
    workspace,
    async peer(data: string, op: 'append' | 'create' = 'append') {
      const epoch = await workspace.claim(binding, grants)
      const bytes = Buffer.from(data)
      return workspace.execute(epoch, { bytes, id: `peer-${data}`, op, path })
    },
  }
}
type Fixture = ReturnType<typeof fixture>

function store(db: DatabaseSync, fields: readonly string[]) {
  const [op, job, expected, hex] = fields
  assert.equal(job, 'script')
  if (op === 'load') {
    assert.equal(fields.length, 2)
    const row = db.prepare('SELECT token, head FROM heads WHERE job=?').get(job)
    return row ? `${row.token}\t${Buffer.from(row.head as Uint8Array).toString('hex')}` : '0'
  }
  assert.equal(op, 'save')
  assert.equal(fields.length, 4)
  assert.ok(expected && /^(0|[1-9]\d*)$/.test(expected))
  assert.ok(hex && hex.length % 2 === 0 && !/[^a-fA-F0-9]/.test(hex))
  const head = Buffer.from(hex, 'hex')
  const row = expected === '0'
    ? db.prepare('INSERT OR IGNORE INTO heads VALUES(?,1,?) RETURNING token').get(job, head)
    : db.prepare('UPDATE heads SET token=token+1,head=? WHERE job=? AND token=? RETURNING token')
        .get(head, job, expected)
  return row ? String(row.token) : 'conflict'
}

function request(fields: readonly string[], epoch: number): Mount.Request {
  const [, owner, op, id, file, data, revision] = fields
  assert.equal(fields.length, 7)
  assert.ok(epoch > 0)
  assert.equal(owner, String(epoch))
  assert.equal(file, path)
  assert.ok(id && data !== undefined)
  const bytes = Buffer.from(data)
  if (op === 'replace') {
    assert.equal(revision, '1')
    assert.equal(data, 'X')
    return { bytes, expectedRevision: 1, id, op, path }
  }
  assert.ok(op === 'append' || op === 'read' || op === 'create')
  assert.equal(revision, '0')
  if (op !== 'create') assert.equal(data, op === 'append' ? 'AB' : '')
  return { bytes, id, op, path }
}

type Run = {
  cutMissing?: boolean
  cutSave?: string
  fixture: Fixture
  incarnation?: string
  loseSave?: number
  result: 'cut' | 'denied' | 'uncertain' | 'conflict' | 'ABCAB' | 'AB' | ''
  source: string
  write?: boolean
}

function terminal(options: Run, line: string) {
  const { result, source } = options
  assert.notEqual(result, 'cut', `${source} ended before SIGKILL: ${line}`)
  const expected = result === 'AB' || result === 'ABCAB' || result === ''
    ? `done\t0\t${Buffer.from(result).toString('hex')}\t`
    : `error\t${result}`
  assert.equal(line, expected, source)
}

async function drive(sdk: Sdk, options: Run) {
  const { fixture: state, incarnation = 'first', result, source, write = true } = options
  const { db, trace, workspace } = state
  const [program, ...args] = programs[sdk]
  const proc = child.spawn(program, [...args, source, incarnation, String(write)], {
    stdio: ['pipe', 'pipe', 'inherit'], timeout: 30_000,
  })
  const closed = once(proc, 'close')
  const output = readline.createInterface({ input: proc.stdout })
  const lines = output[Symbol.asyncIterator]()
  const effects: Mount.Request[] = []
  let epoch = 0
  let token = 0
  try {
    for (let step = 0; ; step++) {
      assert.ok(step < 256)
      const frame = await lines.next()
      assert.ok(!frame.done, `${sdk} stopped during ${source}`)
      const fields = frame.value.split('\t')
      const [op] = fields
      if (op === 'done' || op === 'error') {
        terminal(options, frame.value)
        break
      }
      if (result === 'denied') assert.equal(op, 'load', 'A mismatched owner may only load')
      if (op === 'load' || op === 'save') {
        const response = store(db, fields)
        assert.notEqual(response, 'conflict')
        token = Number.parseInt(response, 10)
        if (op === 'save') trace.push(frame.value)
        if (frame.value === options.cutSave) break
        const lost = op === 'save' && token === options.loseSave
        proc.stdin.write(lost ? 'uncertain\n' : `${response}\n`)
      } else if (op === 'claim') {
        assert.equal(frame.value, `claim\tdemo\tsqlite\tdocs\tfirst\ttrue\t${write}\t128`)
        epoch = await workspace.claim(binding, { ...grants, write })
        proc.stdin.write(`${epoch}\n`)
      } else {
        assert.equal(op, 'execute')
        const effect = request(fields, epoch)
        effects.push(effect)
        trace.push(frame.value)
        if (effect.op === 'create')
          assert.equal(Buffer.from(effect.bytes).toString(), source === empty ? '' : 'AB')
        const response = await execute(workspace, { effect, epoch })
        if (result === 'cut' && (options.cutMissing || response !== 'not-found')) {
          assert.equal(options.cutSave, undefined)
          if (options.cutMissing) assert.equal(response, 'not-found')
          else assert.equal(response, source === empty ? '1\t' : '1\tAB')
          assert.ok(state.published.includes(effect.id))
          assert.ok(token > 0)
          break
        }
        proc.stdin.write(`${response}\n`)
      }
    }
    if (result === 'cut') assert.ok(proc.kill('SIGKILL'))
    assert.ok((await lines.next()).done)
    assert.deepEqual(await closed, result === 'cut' ? [null, 'SIGKILL'] : [0, null])
    return { effects, token }
  } finally {
    output.close()
    if (proc.exitCode === null && proc.signalCode === null) proc.kill('SIGKILL')
    await closed
  }
}

async function execute(workspace: Mount.Worker, options: { effect: Mount.Request; epoch: number }) {
  try {
    const reply = await workspace.execute(options.epoch, options.effect)
    if (options.effect.op === 'create') {
      assert.equal(reply.revision, 1)
      assert.deepEqual(Buffer.from(reply.bytes), options.effect.bytes)
    }
    return `${reply.revision}\t${Buffer.from(reply.bytes).toString()}`
  } catch (error) {
    assert.ok(error instanceof Mount.MountError)
    if (error.code === 'not-found' && options.effect.op === 'read') return error.code
    assert.ok(error.code === 'uncertain' || error.code === 'conflict')
    return error.code
  }
}

function current(db: DatabaseSync, expected = { hex: '414243', revision: 2 }) {
  const rows = db.prepare('SELECT path, hex(bytes), revision FROM files').all()
  assert.deepEqual(rows.map(row => Object.values(row)), [[path, expected.hex, expected.revision]])
}

async function transfer(from: Sdk, to: Sdk) {
  using db = new DatabaseSync(':memory:')
  const state = fixture(db)
  const run = { fixture: state, source: script }
  const cut = await drive(from, { ...run, result: 'cut' })
  assert.deepEqual(cut.effects.map(item => item.op), ['append'])
  await drive(to, { ...run, incarnation: 'second', result: 'denied' })
  await state.peer('C')
  const resumed = await drive(to, { ...run, result: 'ABCAB' })
  assert.deepEqual(resumed.effects.map(item => item.op), ['append', 'read'])
  assert.deepEqual(resumed.effects[0], cut.effects[0])
  assert.deepEqual(state.published, [cut.effects[0]!.id, 'peer-C', resumed.effects[1]!.id])
  current(db)
  return { token: cut.token, trace: state.trace }
}

async function replace(from: Sdk, to: Sdk) {
  using db = new DatabaseSync(':memory:')
  const state = fixture(db)
  await state.peer('AB')
  const run = { fixture: state, source: 'printf X > /w/log' }
  const cut = await drive(from, { ...run, result: 'cut' })
  assert.deepEqual(cut.effects.map(item => item.op), ['read'])
  await state.peer('C')
  const resumed = await drive(to, { ...run, result: 'conflict' })
  assert.deepEqual(resumed.effects.map(item => item.op), ['read', 'replace'])
  assert.deepEqual(resumed.effects[0], cut.effects[0])
  assert.notEqual(resumed.effects[1]!.id, cut.effects[0]!.id)
  current(db)
  return state.trace
}

async function widen(from: Sdk, to: Sdk) {
  using db = new DatabaseSync(':memory:')
  const run = { fixture: fixture(db), source: 'cat /w/log' }
  await run.fixture.peer('AB')
  await drive(from, { ...run, result: 'cut', write: false })
  await drive(to, { ...run, result: 'denied' })
  await drive(to, { ...run, result: 'AB', write: false })
  return run.fixture.trace
}

async function uncertain(pair: { from: Sdk; to: Sdk }, source: string) {
  using db = new DatabaseSync(':memory:')
  const run = { fixture: fixture(db, true), result: 'uncertain', source } as const
  const first = await drive(pair.from, run)
  const next = await drive(pair.to, run)
  const ops = source === append ? ['append'] : ['read', 'create']
  assert.deepEqual(first.effects.map(item => item.op), ops)
  assert.deepEqual(next.effects, first.effects.slice(-1))
  assert.deepEqual(run.fixture.published, source === append ? [] : [first.effects[0]!.id])
  assert.equal(db.prepare('SELECT * FROM files').get(), undefined)
  const pending = db.prepare('SELECT id FROM journal WHERE revision IS NULL').all()
  assert.deepEqual(pending.map(row => row.id), [first.effects.at(-1)!.id])
  return run.fixture.trace
}

async function created(pair: { from: Sdk; to: Sdk }, source: string) {
  using db = new DatabaseSync(':memory:')
  const state = fixture(db)
  const run = { fixture: state, source }
  const cut = await drive(pair.from, { ...run, result: 'cut' })
  assert.deepEqual(cut.effects.map(item => item.op), ['read', 'create'])
  const effect = cut.effects[1]!
  assert.notEqual(cut.effects[0]!.id, effect.id)
  const head = state.trace.at(-2)!
  assert.ok(head.startsWith('save\t'))
  await state.peer('C')
  const resumed = await drive(pair.to, { ...run, result: '' })
  assert.deepEqual(resumed.effects, [effect])
  assert.deepEqual(state.published, [cut.effects[0]!.id, effect.id, 'peer-C'])
  current(db, { hex: source === empty ? '43' : '414243', revision: 2 })
  return { effect, head, trace: state.trace }
}

async function raced(pair: { from: Sdk; to: Sdk; cutMissing: boolean }, saved: Awaited<ReturnType<typeof created>>) {
  using db = new DatabaseSync(':memory:')
  const state = fixture(db)
  const run = { fixture: state, source: create }
  // Cut either side of the CAS that separates the missing read from create.
  const boundary = pair.cutMissing ? { cutMissing: true } : { cutSave: saved.head }
  const cut = await drive(pair.from, { ...run, ...boundary, result: 'cut' })
  assert.deepEqual(cut.effects.map(item => item.op), ['read'])
  const read = cut.effects[0]!
  assert.deepEqual(state.published, [read.id])
  await state.peer('B', 'create')
  const resumed = await drive(pair.to, { ...run, result: 'conflict' })
  assert.deepEqual(resumed.effects, pair.cutMissing ? [read, saved.effect] : [saved.effect])
  assert.deepEqual(state.published, [read.id, 'peer-B', saved.effect.id])
  current(db, { hex: '42', revision: 1 })
  const epoch = await state.workspace.claim(binding, grants)
  assert.equal(await execute(state.workspace, { effect: read, epoch }), 'not-found')
  const fresh = { ...read, id: 'fresh' }
  assert.equal(await execute(state.workspace, { effect: fresh, epoch }), '1\tB')
  return state.trace
}

async function ambiguous(pair: { from: Sdk; to: Sdk }, token: number) {
  using db = new DatabaseSync(':memory:')
  const run = { fixture: fixture(db), source: script }
  // Lose the successful CAS reply at the checkpoint just before append dispatch.
  const lost = await drive(pair.from, { ...run, loseSave: token, result: 'uncertain' })
  assert.equal(lost.token, token)
  assert.deepEqual(lost.effects, [])
  const cut = await drive(pair.to, { ...run, result: 'cut' })
  assert.deepEqual(cut.effects.map(item => item.op), ['append'])
  assert.deepEqual(run.fixture.published, [cut.effects[0]!.id])
  return run.fixture.trace
}

async function compare(from: Sdk, to: Sdk) {
  const saved = await transfer(from, to)
  const pair = { from, to }
  const published = await created(pair, create)
  return [
    saved.trace,
    await replace(from, to),
    await widen(from, to),
    await uncertain(pair, append),
    await ambiguous(pair, saved.token),
    published.trace,
    await raced({ ...pair, cutMissing: true }, published),
    await raced({ ...pair, cutMissing: false }, published),
    await uncertain(pair, create),
    (await created(pair, empty)).trace,
  ]
}

async function main() {
  let reference: string[][] | undefined
  for (const from of hosts) for (const to of hosts) {
    const traces = await compare(from, to)
    reference ??= traces
    assert.deepEqual(traces, reference, `${from} -> ${to}: checkpoint or request drift`)
    process.stdout.write(`${from} -> ${to}: AB@1, ABC@2, denied, conflict, uncertain, lost CAS, ` +
      'create, saved absence, peer create, uncertain create, empty create\n')
  }
}

await main()
