/** @module Kill both the waiting SDK and its journal host, then recover in a new process. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import { once } from 'node:events'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Os } from '../../bindings/ts/dist/lite/index.js'
import { javascript } from '../../bindings/ts/dist/programs/index.js'

const drivers = {
  rust: ['target/release/transfer-rust'],
  wasm: [process.execPath, 'tests/sdk/transfer-wasm.ts'],
  zig: ['zig-out/bin/transfer'],
} as const
type Host = keyof typeof drivers
const workers = {
  rust: ['target/release/transfer-worker'],
  wasm: [process.execPath, 'tests/sdk/transfer-worker.ts'],
  zig: ['zig-out/bin/transfer-worker'],
} as const
const hosts = Object.keys(drivers) as Host[]
const recovery = {
  rust: ['target/debug/examples/recovery'],
  wasm: [
    process.execPath,
    '--import',
    './bindings/ts/scripts/resolve.ts',
    'bindings/ts/examples/recovery.ts',
  ],
  zig: ['zig-out/bin/example-recovery'],
} as const
const source = `text(await tools.calculate() + '/' + await tools.read())`
const options = { killSignal: 'SIGKILL', maxBuffer: 8 << 20, timeout: 15_000 } as const

// Persist one complete head while the writer still owns it. A timeout cannot count as a kill.
async function fileCrash(host: Host, cut: string) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'python-file-'))
  const file = path.join(dir.path, 'head')
  const [program, ...prefix] = recovery[host]
  const writer = child.spawn(program, [...prefix, `crash-${cut}`], {
    timeout: options.timeout,
    killSignal: 'SIGTERM',
  })
  const closed = once(writer, 'close')
  const errors: Buffer[] = []
  writer.stderr.on('data', (chunk) => errors.push(chunk))
  let frame = Buffer.alloc(0)
  try {
    for await (const chunk of writer.stdout) {
      frame = Buffer.concat([frame, chunk])
      assert.ok(frame.length <= 4 + (28 << 10))
      if (frame.length < 4 || frame.length < 4 + frame.readUInt32LE()) continue
      assert.equal(frame.length, 4 + frame.readUInt32LE())
      fs.writeFileSync(file, frame.subarray(4), { flag: 'wx', flush: true })
      assert.ok(writer.kill('SIGKILL'))
      break
    }
  } finally {
    writer.stdin.end()
  }
  assert.deepEqual(await closed, [null, 'SIGKILL'], `${host} ${cut}: ${Buffer.concat(errors)}`)
  assert.equal(errors.length, 0)
  const head = fs.readFileSync(file)
  assert.deepEqual(head.subarray(0, 32), crypto.hash('sha256', head.subarray(32), 'buffer'))
  return head
}

async function pythonFiles() {
  const heads = new Set<string>()
  for (const cut of ['file', 'accepted', 'recorded']) {
    let reference: Buffer | undefined
    for (const from of hosts) {
      for (const to of hosts) {
        const input = await fileCrash(from, cut)
        reference ??= input
        assert.deepEqual(input, reference, `${from} ${cut}: checkpoint bytes differ`)
        heads.add(input.subarray(0, 32).toString('hex'))
        const [program, ...prefix] = recovery[to]
        const result = child.spawnSync(program, [...prefix, `resume-${cut}`], { ...options, input })
        assert.ifError(result.error)
        assert.equal(result.status, 0, `${from}->${to} ${cut}: ${result.stderr}`)
        assert.equal(result.stderr.length, 0)
        assert.deepEqual(result.stdout, Buffer.from(cut === 'accepted' ? 'failed' : 'AB\n'))
        process.stdout.write(`${from}->${to} SIGKILL ${cut}: ${result.stdout.toString().trim()}\n`)
      }
    }
  }
  assert.equal(heads.size, 3)
}

function run(host: Host, request: { args: string[]; input: Uint8Array }) {
  const [program, ...prefix] = drivers[host]
  return child.execFileSync(program, [...prefix, ...request.args], {
    ...options,
    input: request.input,
  })
}

function worker(host: Host, args: string[]) {
  const [program, ...prefix] = workers[host]
  return child.execFileSync(program, [...prefix, ...args], { ...options, encoding: 'utf8' })
}

function key(job: string, snapshot: Uint8Array) {
  return JSON.stringify({
    job,
    workspace: 'private',
    provider: 'programs-v1',
    source,
    input: '[31,11]',
    waiter: 1,
    tool: 'calculate',
    fuel: 100_000,
    checkpoint: crypto.createHash('sha256').update(snapshot).digest('hex'),
  })
}

// The SDK process holds the original cell open until both commits reach the selected cut.
async function crash(db: DatabaseSync, plan: { from: Host; cut: string; dir: string }) {
  const [program, ...prefix] = drivers[plan.from]
  const file = path.join(plan.dir, 'wait')
  const fd = fs.openSync(file, 'wx')
  const live = child.spawn(program, [...prefix, 'start', source], {
    env: { ...process.env, TRANSFER_LIVE: '1' },
    stdio: ['pipe', fd, 'pipe'],
    timeout: 12_000,
    killSignal: 'SIGKILL',
  })
  fs.closeSync(fd)
  const exit = once(live, 'exit')
  try {
    let ready = ''
    for await (const chunk of live.stderr!) {
      ready += chunk
      if (ready.includes('\n')) break
    }
    const snapshot = fs.readFileSync(file)
    assert.equal(ready, `${snapshot.length}\n`)
    assert.ok(snapshot.length > 0 && snapshot.length <= 8 << 20)
    const job = crypto.randomUUID()
    const identity = key(job, snapshot)
    db.exec(`CREATE TABLE intent(job TEXT PRIMARY KEY, snapshot BLOB, identity TEXT UNIQUE);
      CREATE TABLE receipt(identity TEXT PRIMARY KEY, answer TEXT);
      CREATE TABLE volume(log TEXT);
      CREATE TABLE dispatch(identity TEXT);
      CREATE TABLE delivery(identity TEXT PRIMARY KEY, snapshot BLOB);
      CREATE TABLE terminal(job TEXT PRIMARY KEY, answer TEXT)`)
    db.prepare('INSERT INTO intent VALUES (?, ?, ?)').run(job, snapshot, identity)
    const answer = dispatch(db, { host: plan.from, identity })
    assert.equal(answer, '42')
    if (plan.cut !== 'append') {
      const id = plan.cut === 'foreign' ? key(crypto.randomUUID(), snapshot) : identity
      db.prepare('INSERT INTO receipt VALUES (?, ?)').run(id, answer)
    }
    assert.ok(live.kill('SIGKILL'))
    assert.deepEqual(await exit, [null, 'SIGKILL'])
    fs.writeSync(1, 'SIGKILL')
    process.kill(process.pid, 'SIGKILL')
  } finally {
    if (live.exitCode === null && !live.killed) live.kill('SIGKILL')
  }
}

function log(db: DatabaseSync) {
  const value = db.prepare('SELECT log FROM volume').get()?.log
  assert.equal(typeof value, 'string')
  return value as string
}

function dispatch(db: DatabaseSync, request: { host: Host; identity: string }) {
  db.prepare('INSERT INTO dispatch VALUES (?)').run(request.identity)
  const prior = db.prepare('SELECT log FROM volume').get()
  const answer = worker(request.host, prior ? ['calculate', log(db)] : ['calculate'])
  db.prepare(prior ? 'UPDATE volume SET log=?' : 'INSERT INTO volume VALUES (?)').run(answer)
  return answer
}

type Policy = { host: Host; read: boolean; replay: boolean }

// Publish the new wait and advance the delivery cursor in a single insert.
function deliver(db: DatabaseSync, policy: Policy) {
  const row = db.prepare('SELECT * FROM intent').get()!
  assert.ok(typeof row.job === 'string' && row.snapshot instanceof Uint8Array)
  const identity = key(row.job, row.snapshot)
  assert.equal(row.identity, identity)
  const delivered = db.prepare('SELECT snapshot FROM delivery WHERE identity=?').get(identity)
  if (delivered) {
    assert.ok(delivered.snapshot instanceof Uint8Array)
    return delivered.snapshot
  }
  const receipt = db.prepare('SELECT answer FROM receipt WHERE identity=?').get(identity)
  const input = row.snapshot
  if (!receipt) return run(policy.host, { args: ['inspect'], input }).toString()
  assert.ok(typeof receipt.answer === 'string')
  const answer = policy.replay ? dispatch(db, { host: policy.host, identity }) : receipt.answer
  const wait = run(policy.host, { args: ['deliver', answer], input })
  db.prepare('INSERT INTO delivery VALUES (?, ?)').run(identity, wait)
  return wait
}

// One owner per database. The cut never enters the recovery decision.
function recover(db: DatabaseSync, policy: Policy) {
  if (!policy.read) return 'denied'
  const row = db.prepare('SELECT job FROM intent').get()!
  assert.ok(typeof row.job === 'string')
  const saved = db.prepare('SELECT answer FROM terminal WHERE job=?').get(row.job)
  if (saved) return saved.answer
  const wait = deliver(db, policy)
  const result =
    typeof wait === 'string'
      ? wait
      : run(policy.host, {
          args: ['finish', worker(policy.host, ['read', log(db)])],
          input: wait,
        }).toString()
  db.prepare('INSERT INTO terminal VALUES (?, ?)').run(row.job, result)
  return result
}

function kill(...args: string[]) {
  const killed = child.spawnSync(process.execPath, [process.argv[1]!, ...args], options)
  assert.ifError(killed.error)
  assert.equal(killed.signal, 'SIGKILL', killed.stderr.toString())
  assert.equal(killed.stdout.toString(), 'SIGKILL')
  return killed.signal
}

function check(from: Host, plan: { to: Host; cut: string }) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'transfer-'))
  const { to, cut } = plan
  const file = path.join(dir.path, 'journal.sqlite')
  const signal = kill(file, from, cut)
  if (cut === 'delivered') kill(file, to, 'read-wait')
  const peer = new DatabaseSync(file)
  peer.prepare('UPDATE volume SET log=?').run(worker(to, ['peer', log(peer)]))
  peer.close()
  using db = new DatabaseSync(file)
  assert.equal(log(db), '42B')
  const policy = { host: to, read: true, replay: cut === 'replay' }
  assert.equal(recover(db, { ...policy, read: false }), 'denied')
  const result = recover(db, policy)
  assert.equal(recover(db, policy), result)
  assert.equal(recover(db, { ...policy, read: false }), 'denied')
  const dispatches = db.prepare('SELECT count(*) AS n FROM dispatch').get()!.n
  const deliveries = db.prepare('SELECT count(*) AS n FROM delivery').get()!.n
  const actual = { result, dispatches, deliveries, log: log(db) }
  const saved = { result: '42/42B', dispatches: 1, deliveries: 1, log: '42B' }
  if (policy.replay) {
    assert.throws(() => assert.deepEqual(actual, saved), assert.AssertionError)
    assert.deepEqual(actual, { result: '42B42/42B42', dispatches: 2, deliveries: 1, log: '42B42' })
  } else if (cut === 'receipt' || cut === 'delivered') assert.deepEqual(actual, saved)
  else assert.deepEqual(actual, { result: 'uncertain', dispatches: 1, deliveries: 0, log: '42B' })
  process.stdout.write(`${JSON.stringify({ from, to, cut, signal, ...actual })}\n`)
}

async function authority() {
  assert.equal(worker('zig', ['authority']), 'ok')
  await using owner = await Os.create({
    programs: [javascript({ tools: { calculate: () => worker('wasm', ['calculate']) } })],
  })
  const job = { source: 'text(await tools.calculate())' }
  const denied = owner.scope({ tools: [] }).scope({})
  assert.throws(() => denied.scope({ tools: ['calculate'] }), { code: 'denied' })
  assert.deepEqual(await denied.js.exec(job), {
    output: [],
    reason: 'permission-denied',
    status: 'failed',
  })
  assert.deepEqual(await owner.js.exec(job), {
    code: 0,
    output: [{ text: '42', type: 'text' }],
    status: 'exited',
  })

  // Each loop spends 60,000 of 100,000 fuel on snapshot 13. A refill would let both finish.
  const loop = 'for(let i=0;i<30000;i++){}'
  for (const host of hosts)
    for (const [before, after] of [
      [loop, ''],
      ['', loop],
      [loop, loop],
    ] as const) {
      const program = `${before};await tools.calculate();await Promise.resolve();${after};text(1)`
      const snapshot = run(host, { args: ['start', program], input: new Uint8Array() })
      const cell = owner.js.restore({ snapshot })
      try {
        const result = cell.resolve({ id: 1, value: '42' })
        if (before && after)
          assert.deepEqual(result, {
            error: { message: 'the cell ran past its step budget' },
            events: [],
            pending: [],
            status: 'failed',
          })
        else
          assert.deepEqual(result, {
            events: [{ text: '1', type: 'text' }],
            pending: [],
            status: 'done',
          })
      } finally {
        cell.close()
      }
    }
}

if (process.argv[4] === 'read-wait') {
  const db = new DatabaseSync(process.argv[2]!)
  const wait = deliver(db, { host: process.argv[3] as Host, read: true, replay: false })
  assert.ok(wait instanceof Uint8Array)
  fs.writeSync(1, 'SIGKILL')
  process.kill(process.pid, 'SIGKILL')
} else if (process.argv[2]) {
  const file = process.argv[2]
  await crash(new DatabaseSync(file), {
    from: process.argv[3] as Host,
    cut: process.argv[4]!,
    dir: path.dirname(file),
  })
} else {
  await pythonFiles()
  await authority()
  for (const from of hosts)
    for (const to of hosts) {
      for (const cut of ['receipt', 'append', 'foreign', 'delivered', 'replay'])
        check(from, { to, cut })
    }
}
