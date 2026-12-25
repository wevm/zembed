/**
 * Run `node tests/sdk/crash.ts [seed]` after the SDK build. Seed 0 cuts before acknowledgment.
 * Each seed schedules a real process death and a peer write around one Code Mode call.
 * The snapshot records the wait. The host records the reply separately from the append.
 * Each seed runs for every pair of a dying host and a recovering host, TypeScript or Rust.
 * The Rust host is the `crash` example, which this script builds with Cargo.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { Runtime } from '../../bindings/ts/dist/index.js'
import { javascript } from '../../bindings/ts/dist/tools/index.js'

const call = { id: 1, input: '42', name: 'append', type: 'tool' } as const
const rust = path.join(import.meta.dirname, '../../target/debug/examples/crash')
const hosts = ['ts', 'rust'] as const
// Rust's standard library has no way to send itself SIGKILL, so its cuts abort.
const signals = { rust: 'SIGABRT', ts: 'SIGKILL' } as const
const cuts = ['receipt', 'append', 'intent', 'delivered'] as const
const peers = ['dead', 'restored', 'before'] as const
const plans = [
  ...cuts.flatMap(cut => peers.map(peer => ({ cut, peer, policy: 'recover' } as const))),
  { cut: 'receipt', peer: 'dead', policy: 'replay' },
  { cut: 'receipt', peer: 'dead', policy: 'overwrite' },
] as const

function schedule(seed: number) {
  const plan = plans[seed]
  assert.ok(plan, `Expected a seed from 0 to ${plans.length - 1}.`)
  return plan
}

function append(file: string, input: string) {
  fs.appendFileSync(file, input, { flush: true })
  return fs.readFileSync(file, 'utf8')
}

async function crash(seed: number) {
  const { cut } = schedule(seed)
  await using machine = await Runtime.create({ tools: [javascript()] })
  const cell = machine.js.spawn(`text(await tools.append('42'))`, { id: 'crash' })
  const named = { ...call, operationId: 'crash/1' }
  assert.deepEqual(cell.state, { events: [named], pending: [named], status: 'waiting' })
  const event = cell.state.events[0]
  assert.ok(event?.type === 'tool')
  assert.ok(typeof event.input === 'string')

  fs.writeFileSync('snapshot', cell.snapshot(), { flag: 'wx', flush: true })
  if (cut === 'intent') process.kill(process.pid, 'SIGKILL')
  const value = append('log', event.input)
  if (cut === 'append') process.kill(process.pid, 'SIGKILL')
  fs.writeFileSync(`reply-${event.id}`, value, { flag: 'wx', flush: true })
  if (cut === 'receipt') process.kill(process.pid, 'SIGKILL')

  // The observer sees output before the host advances its checkpoint.
  const result = cell.resolve({ id: event.id, value })
  assert.equal(result.status, 'ok')
  fs.writeSync(1, JSON.stringify(result.events))
  process.kill(process.pid, 'SIGKILL')
}

async function resume(dir: string, seed: number, host: (typeof hosts)[number]) {
  const { peer, policy } = schedule(seed)
  if (host === 'rust') {
    const events = child.execFileSync(rust, ['resume', dir, peer, policy], { encoding: 'utf8' })
    return JSON.parse(events) as unknown[]
  }
  const file = path.join(dir, 'log')
  await using machine = await Runtime.create({ tools: [javascript()] })
  const cell = machine.js.restore({ snapshot: fs.readFileSync(path.join(dir, 'snapshot')) })
  try {
    assert.deepEqual(cell.state, { events: [], pending: [call], status: 'waiting' })
    const pending = cell.state.pending[0]
    assert.ok(pending?.type === 'tool')
    assert.ok(typeof pending.input === 'string')
    const { id, input } = pending
    if (peer === 'restored') append(file, 'B')

    // Recovery consults only the journal, never the cut or the current file contents.
    const receipt = path.join(dir, `reply-${id}`)
    if (!fs.existsSync(receipt)) {
      const result = cell.reject({ id, message: 'uncertain' })
      assert.equal(result.status, 'failed')
      assert.equal(result.error.message, 'Error: uncertain')
      assert.deepEqual(result.pending, [])
      return result.events
    }

    const value = (() => {
      if (policy === 'replay') return append(file, input)
      if (policy === 'overwrite') fs.writeFileSync(file, input)
      return fs.readFileSync(receipt, 'utf8')
    })()
    const result = cell.resolve({ id, value })
    assert.equal(result.status, 'ok')
    assert.deepEqual(result.pending, [])
    assert.throws(() => cell.resolve({ id, value }), { code: 'unknown-call' })
    return result.events
  } finally {
    cell.close()
  }
}

async function check(seed: number, worker: (typeof hosts)[number], host: (typeof hosts)[number]) {
  const plan = schedule(seed)
  const { cut, peer, policy } = plan
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zembed-crash-'))
  const file = path.join(dir, 'log')
  try {
    fs.writeFileSync(file, '')
    if (peer === 'before') append(file, 'B')
    const [command, args] = worker === 'rust'
      ? [rust, ['worker', cut]]
      : [process.execPath, [import.meta.filename, String(seed)]]
    const run = child.spawnSync(command, args, {
      cwd: dir,
      encoding: 'utf8',
      env: { ...process.env, ZEMBED_CRASH_WORKER: '1' },
      timeout: 10_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, signals[worker], run.stderr)
    const prefix = peer === 'before' ? 'B' : ''
    const original = prefix + '42'
    assert.equal(fs.readFileSync(file, 'utf8'), cut === 'intent' ? prefix : original)
    if (peer === 'dead') append(file, 'B')

    const events = await resume(dir, seed, host)
    const bytes = fs.readFileSync(file, 'utf8')
    const intact = peer === 'before' ? 'B42' : '42B'
    const expected = { overwrite: '42', recover: intact, replay: '42B42' }
    assert.equal(bytes, cut === 'intent' ? 'B' : expected[policy])

    // A stale snapshot can repeat output that escaped before the crash.
    const reply = [{ text: original, type: 'text' }]
    const prior: unknown = run.stdout ? JSON.parse(run.stdout) : []
    assert.deepEqual(prior, cut === 'delivered' ? reply : [])
    const uncertain = cut === 'intent' || cut === 'append'
    const text = policy === 'replay' ? '42B42' : original
    assert.deepEqual(events, uncertain ? [] : [{ text, type: 'text' }])
    const count = events.length + prior.length
    const line = `${seed} ${worker}->${host} ${cut}/${peer}/${policy}: file=${bytes} outputs=${count}`
    process.stdout.write(`${line}\n`)
  } catch (cause) {
    throw new Error(`Seed ${seed} ${worker}->${host}: ${JSON.stringify(plan)}`, { cause })
  } finally {
    fs.rmSync(dir, { force: true, recursive: true })
  }
}

async function checkHosts(seed: number) {
  for (const worker of hosts) for (const host of hosts) await check(seed, worker, host)
}

const seed = process.argv[2]
if (process.env.ZEMBED_CRASH_WORKER === '1') await crash(Number(seed))
else {
  child.execFileSync('cargo', ['build', '--locked', '--example', 'crash'], {
    stdio: ['ignore', 'ignore', 'inherit'],
  })
  if (seed !== undefined) await checkHosts(Number(seed))
  else for (const index of plans.keys()) await checkHosts(index)
}
