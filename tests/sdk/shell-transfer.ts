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
    async peer(data: string) {
      const epoch = await workspace.claim(binding, grants)
      const bytes = Buffer.from(data)
      return workspace.execute(epoch, { bytes, id: `peer-${data}`, op: 'append', path })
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
  assert.ok(op === 'append' || op === 'read')
  assert.equal(revision, '0')
  assert.equal(data, op === 'append' ? 'AB' : '')
  return { bytes, id, op, path }
}

type Run = {
  fixture: Fixture
  incarnation?: string
  loseSave?: number
  result: 'cut' | 'denied' | 'uncertain' | 'conflict' | 'ABCAB' | 'AB'
  source: string
  write?: boolean
}

function terminal(options: Run, line: string) {
  const { result, source } = options
  assert.notEqual(result, 'cut')
  const expected = result === 'AB' || result === 'ABCAB'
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
        const response = await execute(workspace, { effect, epoch })
        if (result === 'cut') {
          assert.equal(response, '1\tAB')
          assert.ok(state.published.includes(effect.id))
          assert.ok(token > 0)
          assert.ok(proc.kill('SIGKILL'))
          break
        }
        proc.stdin.write(`${response}\n`)
      }
    }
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
    return `${reply.revision}\t${Buffer.from(reply.bytes).toString()}`
  } catch (error) {
    assert.ok(error instanceof Mount.MountError)
    assert.ok(error.code === 'uncertain' || error.code === 'conflict')
    return error.code
  }
}

function current(db: DatabaseSync) {
  const rows = db.prepare('SELECT path, hex(bytes), revision FROM files').all()
  assert.deepEqual(rows.map(row => Object.values(row)), [[path, '414243', 2]])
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

async function uncertain(from: Sdk, to: Sdk) {
  using db = new DatabaseSync(':memory:')
  const run = { fixture: fixture(db, true), result: 'uncertain', source: append } as const
  const first = await drive(from, run)
  const next = await drive(to, run)
  assert.deepEqual(first.effects.map(item => item.op), ['append'])
  assert.deepEqual(next.effects, first.effects)
  assert.deepEqual(run.fixture.published, [])
  assert.equal(db.prepare('SELECT * FROM files').get(), undefined)
  const pending = db.prepare('SELECT id FROM journal WHERE revision IS NULL').all()
  assert.deepEqual(pending.map(row => row.id), [first.effects[0]!.id])
  return run.fixture.trace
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
  return [
    saved.trace,
    await replace(from, to),
    await widen(from, to),
    await uncertain(from, to),
    await ambiguous({ from, to }, saved.token),
  ]
}

async function main() {
  let reference: string[][] | undefined
  for (const from of hosts) for (const to of hosts) {
    const traces = await compare(from, to)
    reference ??= traces
    assert.deepEqual(traces, reference, `${from} -> ${to}: checkpoint or request drift`)
    process.stdout.write(`${from} -> ${to}: AB@1, ABC@2, denied, conflict, uncertain, lost CAS\n`)
  }
}

await main()
