/**
 * Check automatic execution and exchange real snapshots across every SDK pair.
 * Each worker checks a hand-computed transcript. A restore repeats only the stored values.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as nodeFs from 'node:fs'
import * as nodeOs from 'node:os'
import * as nodePath from 'node:path'
import { Errors, type Files, Image, type Live, Runtime, type State } from '../../bindings/ts/dist/index.js'
import { github, live } from '../../bindings/ts/dist/backends/index.js'
import { memory } from '../../bindings/ts/dist/stores/index.js'
import { fs, javascript, network, python, search, sh, tool } from '../../bindings/ts/dist/tools/index.js'
import * as programs from './programs.ts'

await using os = await Runtime.create({ tools: [javascript({ typescript: true })] })
const cases = [
  {
    source: `
      const box = await Promise.resolve({ n: 3 })
      let alias = box
      const bump = (() => { let step: number = 0; return () => box.n += ++step })()
      text(bump())`,
    next: `await 0; text([alias.n, bump(), alias === box, globalThis.box === undefined])`,
    slice: 0,
    start: 'ok[]text:4|',
    resume: 'ok[]text:[4,6,true,true]|',
  },
  {
    source: `
      const first = tools.a(7)
      text('between')
      const second = tools.b(11).catch(error => error.message)
      store('key', 3)
      yield_control()
      const n: number = await first
      text([n, await second, load('key')])`,
    slice: 0,
    start: 'waiting[1,2,]a:1:7|text:between|b:2:11|key=3|yield|',
    resume: 'waiting[1,2,]key=3|waiting[1,]ok[]text:[42,"denied",3]|',
  },
  {
    source: `
      let total: number = 0
      for (let i = 1; i <= 5000; ++i) total += i
      text([total + await tools.market.offset(1), typeof runtime === 'undefined'])`,
    slice: 500,
    start: 'paused[]',
    resume: 'paused[]waiting[1,]market.offset:1:1|ok[]text:[12502542,true]|',
  },
  {
    source: `
      const id = setTimeout(() => text('unexpected'), 123)
      clearTimeout(id)
      text(await tools.b(0).catch(() => 'caught'))`,
    slice: 0,
    start: 'waiting[2,]setTimeout:1:123|clear:1|b:2:0|',
    resume: 'waiting[2,]ok[]text:caught|',
  },
  {
    // A single step retires both an old timer and the answered call, then adds a new call.
    source: `
      const timer = setTimeout(() => text('late'), 123)
      const a = tools.a(1).catch(error => error.message)
      const b = tools.b(2)
      const c = tools.c(3)
      const d = tools.d(4)
      await tools.e(5)
      clearTimeout(timer)
      const f = tools.f(6)
      text(await Promise.all([a,b,c,d,f]))`,
    slice: 0,
    start: 'waiting[1,2,3,4,5,6,]setTimeout:1:123|a:2:1|b:3:2|c:4:3|d:5:4|e:6:5|',
    resume: 'waiting[1,2,3,4,5,6,]waiting[2,3,4,5,7,]clear:1|f:7:6|' +
      'waiting[2,3,4,5,]waiting[2,3,4,]waiting[2,3,]waiting[2,]ok[]text:["denied",42,42,42,42]|',
  },
  {
    // The context crosses the snapshot without entering the source, and stays frozen.
    context: { list: [1], n: 7, root: '/' },
    source: `
      import * as cell from 'zembed:cell'
      const n: number = await tools.a(cell.context.n)
      let refused = false
      try { cell.context.list.push(2) } catch { refused = true }
      text([n, cell.context.root, refused, cell.context.list, Object.isFrozen(cell)])`,
    slice: 0,
    start: 'waiting[1,]a:1:7|',
    resume: 'waiting[1,]ok[]text:[42,"/",true,[1],true]|',
  },
  {
    // Messages keep their place among outputs and calls, and a thaw never repeats them.
    source: `
      import * as cell from 'zembed:cell'
      text('a')
      cell.emit('progress', { step: 1 })
      const n: number = await tools.a(1)
      cell.emit('done')
      let refused = 0
      for (const args of [[''], ['x', () => 1], [1, 2]]) try { cell.emit(...args) } catch { refused++ }
      text([n, refused])`,
    slice: 0,
    start: 'waiting[1,]text:a|message:progress:{"step":1}|a:1:1|',
    resume: 'waiting[1,]ok[]message:done:null|text:[42,3]|',
  },
  {
    // A taken handle stays taken across the snapshot. An untaken one survives it.
    bytes: { input: [1, 2, 255], later: [7] },
    source: `
      import * as cell from 'zembed:cell'
      const data = cell.bytes.take('input')
      const n: number = await tools.a(data.length)
      let again = 'taken'
      try { cell.bytes.take('input') } catch { again = 'refused' }
      text([n, Array.from(data), again, Array.from(cell.bytes.take('later'))])`,
    slice: 0,
    start: 'waiting[1,]a:1:3|',
    resume: 'waiting[1,]ok[]text:[42,[1,2,255],"refused",[7]]|',
  },
  {
    // A seeded cell reads its clock and generator from the snapshot. Its clock never reads
    // earlier than `startedAt` or a settled call's `now`, both past the hosts' clocks in 2100.
    // The expected numbers are xorshift64* from seed 7.
    deterministic: { now: 4102444800250, seed: 7, startedAt: 4102444800000 },
    source: `
      const before = [Date.now(), performance.now(), Math.random()]
      const n: number = await tools.a(1)
      text([...before, n, Date.now(), performance.now(), Math.random()])`,
    slice: 0,
    start: 'waiting[1,]a:1:1|',
    resume: 'waiting[1,]ok[]text:[4102444800000,0,0.8202466665411988,42,4102444800250,250,' +
      '0.9282901565044228]|',
  },
  {
    // Logs, notices and audio keep their place among calls, a thaw never repeats them, and only
    // the report that ends the run carries the returned value.
    source: `
      console.log('start', 1)
      notify('waiting')
      const n: number = await tools.a(2)
      audio('data:audio/wav;base64,UklGRg==')
      console.warn({ n })
      return { done: true, n }`,
    slice: 0,
    start: 'waiting[1,]log:log:start 1|notice:waiting|a:1:2|',
    resume: 'waiting[1,]ok[]audio:data:audio/wav;base64,UklGRg==|log:warn:{"n":42}|' +
      'value:{"done":true,"n":42}|',
  },
  {
    // A session turn's last expression is its value, and a later turn reads the closure.
    source: `let n: number = 40; globalThis.next = () => ++n; n + 1`,
    next: `next() * 2 + await 0`,
    slice: 0,
    start: 'ok[]value:41|',
    resume: 'ok[]value:82|',
  },
] as const

type Scenario = (typeof cases)[number]
type Worker = (scenario: Scenario, snapshot?: Uint8Array) => {
  line: string
  bytes: Uint8Array
}

function native(path: string): Worker {
  return (scenario, snapshot) => {
    const args = [scenario.source, String(scenario.slice)]
    if ('next' in scenario) args.push(scenario.next)
    const context = 'context' in scenario ? JSON.stringify(scenario.context) : undefined
    const handles = 'bytes' in scenario
      ? Object.entries(scenario.bytes).map(([name, data]) =>
        `${name}:${Buffer.from(data).toString('hex')}`).join(',')
      : undefined
    const bytes = child.execFileSync(path, args, {
      env: {
        ...process.env,
        ...(context !== undefined && { ZEMBED_CONTEXT: context }),
        ...(handles !== undefined && { ZEMBED_BYTES: handles }),
        ...('deterministic' in scenario && {
          ZEMBED_DETERMINISTIC: `${scenario.deterministic.seed}:${scenario.deterministic.startedAt}`,
          ZEMBED_NOW: String(scenario.deterministic.now),
        }),
      },
      input: snapshot ?? new Uint8Array(),
      maxBuffer: 9 << 20,
      timeout: 10000,
    })
    const end = bytes.indexOf(10)
    assert.ok(end >= 0)
    return { bytes: bytes.subarray(end + 1), line: bytes.toString('utf8', 0, end) }
  }
}

function describe(state: State) {
  let line = `${state.status}[${state.pending.map(call => `${call.id},`).join('')}]`
  for (const event of state.events) {
    switch (event.type) {
      case 'tool': line += `${event.name}:${event.id}:${JSON.stringify(event.input)}|`; break
      case 'timer': line += `setTimeout:${event.id}:${event.delayMs}|`; break
      case 'timer-cleared': line += `clear:${event.id}|`; break
      case 'message': line += `message:${event.name}:${JSON.stringify(event.data)}|`; break
      case 'text': line += `text:${event.text}|`; break
      case 'store': line += `${event.key}=${JSON.stringify(event.value)}|`; break
      case 'yield': line += 'yield|'; break
      case 'log': line += `log:${event.level}:${event.text}|`; break
      case 'notice': line += `notice:${event.text}|`; break
      case 'audio': line += `audio:${event.dataUrl}|`; break
      case 'image': assert.fail('Unexpected image.')
    }
  }
  if (state.value !== undefined) line += `value:${JSON.stringify(state.value)}|`
  return line
}

const wasm: Worker = (scenario, snapshot) => {
  if ('next' in scenario) {
    const session = snapshot ? os.js.session.restore({ snapshot }) : os.js.session.create()
    try {
      // The restored turn opts out of TypeScript, as the other workers do.
      const turn = snapshot
        ? session.spawn(scenario.next, { typescript: false })
        : session.spawn(scenario.source)
      return { bytes: snapshot ? new Uint8Array() : session.snapshot(), line: describe(turn.state) }
    } finally {
      session.close()
    }
  }
  const cell = snapshot ? os.js.restore({ snapshot }) : os.js.spawn(scenario.source, {
    ...('context' in scenario && { context: scenario.context }),
    ...('deterministic' in scenario && {
      deterministic: {
        seed: scenario.deterministic.seed, startedAt: scenario.deterministic.startedAt,
      },
    }),
    ...('bytes' in scenario && {
      bytes: Object.fromEntries(Object.entries(scenario.bytes).map(([name, data]) =>
        [name, new Uint8Array(data)])),
    }),
    limits: { slice: scenario.slice },
  })
  try {
    let line = describe(cell.state)
    if (!snapshot) return { bytes: cell.snapshot(), line }
    for (let step = 0; step < 1024; step++) {
      const state = cell.state
      if (state.status === 'paused') cell.proceed()
      else if (state.status === 'waiting') {
        const call = state.pending.at(-1)
        assert.ok(call)
        if (call.id === 2) cell.reject({ id: call.id, message: 'denied' })
        else cell.resolve({
          id: call.id,
          ...('deterministic' in scenario && { now: scenario.deterministic.now }),
          value: 42,
        })
      } else return { bytes: new Uint8Array(), line }
      if (cell.state.status !== 'paused') line += describe(cell.state)
    }
    assert.fail('Too many steps.')
  } finally {
    cell.close()
  }
}

const rust = 'target/debug/examples/parity'
const zig = programs.zig('sdk-parity')
// The Swift worker links Apple's frameworks, so only a Mac names it (the Swift CI job).
const swift = process.env.ZEMBED_SWIFT_PARITY
const natives: Record<string, string> = { rust, zig, ...(swift && { swift }) }
const workers: Record<string, Worker> = { wasm }
for (const [name, path] of Object.entries(natives)) workers[name] = native(path)
const count = Object.keys(workers).length
const pairs = `all ${count * count} SDK pairs`

// Measure the public settlement path, including the bridge. The first report outlives every
// compaction. Its pending list stays in issue order, while the first reply wins the race.
function drain(host: string, ids: readonly number[]) {
  const source = `
    const calls = []
    for (let i = 1; i <= ${ids.length}; i++) calls.push(tools.t(i))
    const first = await Promise.race(calls)
    const values = await Promise.all(calls)
    let total = 0
    for (let i = 0; i < values.length; ++i) total += (i + 1) * values[i]
    text([first, total])`
  if (host !== 'wasm') return child.execFileSync(natives[host]!, ['--drain', source, ids.join(',')], {
    encoding: 'utf8', input: '', timeout: 60000,
  })
  const cell = os.js.spawn(source)
  const first = ids[0]!
  try {
    const retained = cell.resolve({ id: first, value: first })
    assert.throws(() => cell.reject({ id: first, message: 'duplicate' }), { code: 'unknown-call' })
    for (const id of ids.slice(1)) cell.resolve({ id, value: id })
    const end = cell.state
    cell.close()
    return describe(retained) + describe(end)
  } finally {
    cell.close()
  }
}

function measure(host: string, order: string, width: number) {
  const ids = Array.from({ length: width }, (_, i) => i + 1)
  if (order === 'reverse') ids.reverse()
  if (order === 'shuffled') {
    let seed = 7
    for (let i = width - 1; i > 0; i--) {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
      const j = seed % (i + 1)
      const swap = ids[i]!
      ids[i] = ids[j]!
      ids[j] = swap
    }
  }
  const pending = ids.slice(1).sort((a, b) => a - b).join(',')
  const sum = width * (width + 1) * (2 * width + 1) / 6
  const expected = `waiting[${pending},]ok[]text:[${ids[0]},${sum}]|`
  const start = performance.now()
  const line = drain(host, ids)
  const elapsed = performance.now() - start
  assert.equal(line, expected, `${host}: ${order} at ${width}`)
  return elapsed
}

for (const host of Object.keys(workers)) {
  for (const order of ['fifo', 'reverse', 'shuffled']) {
    measure(host, order, 8)
    const small = measure(host, order, 1000)
    const large = measure(host, order, 10000)
    process.stdout.write(`${host} ${order} 1k→10k: ${small.toFixed(1)}→${large.toFixed(1)} ms\n`)
    assert.ok(large < 30 * small, `${host} ${order}: ${large / small}x growth`)
  }
}

for (const scenario of cases) {
  for (const [from, start] of Object.entries(workers)) {
    const checkpoint = start(scenario)
    assert.equal(checkpoint.line, scenario.start, from)
    assert.ok(checkpoint.bytes.length > 0)
    for (const [to, restore] of Object.entries(workers)) {
      const result = restore(scenario, checkpoint.bytes)
      assert.equal(result.line, scenario.resume, `${from} to ${to}`)
    }
  }
}
process.stdout.write(`Differential (${count}): ${cases.length} scenarios across ${pairs}.\n`)

// `next` runs the runtime's timers and nested runs and yields only the host's calls, so each
// SDK restores a checkpoint taken in another SDK's loop body and finishes it the same way.
{
  const source = `
    text('started')
    const t = await new Promise(r => setTimeout(() => r('t'), 1))
    const a = tools.a(1).catch(error => error.message)
    const b = tools.b(2).catch(error => error.message)
    const winner = await Promise.race([a, b])
    const child = await tools.js.exec('6 * 7')
    text([t, winner, await a, child.value, child.logs.length])`
  const start = 'waiting[2,3,]text:started|setTimeout:1:1|a:2:1|b:3:2|'
  const resume = 'result:text:started|text:["t","late",42,42,0]|'
  const run = async (checkpoint?: Uint8Array) => {
    using cell = checkpoint ? os.js.restore({
      checkpoint, replies: [{ id: 3, message: 'late' }, { id: 2, value: 42 }],
    }) : os.js.spawn(source)
    let line = ''
    for await (const state of cell) {
      line += describe(state)
      if (!checkpoint) {
        const bytes = await cell.checkpoint()
        cell.close()
        return { bytes, line }
      }
      cell.resolve({ id: state.pending[0]!.id, value: 42 })
    }
    const output = cell.result?.output.map((item) => item.type === 'text' ? item.text : '')
    return { bytes: new Uint8Array(), line: `${line}result:${output?.map((text) => `text:${text}|`).join('')}` }
  }
  const loop = (path: string) => async (snapshot?: Uint8Array) => {
    const bytes = child.execFileSync(path, ['--loop', source], {
      input: snapshot ?? new Uint8Array(), maxBuffer: 9 << 20, timeout: 10000,
    })
    const end = bytes.indexOf(10)
    return { bytes: bytes.subarray(end + 1), line: bytes.toString('utf8', 0, end) }
  }
  const hosts: Record<string, (snapshot?: Uint8Array) => Promise<{ bytes: Uint8Array, line: string }>> = { wasm: run }
  for (const [name, path] of Object.entries(natives)) hosts[name] = loop(path)
  for (const [from, first] of Object.entries(hosts)) {
    const checkpoint = await first()
    assert.equal(checkpoint.line, start, from)
    for (const [to, then] of Object.entries(hosts))
      assert.equal((await then(checkpoint.bytes)).line, resume, `${from} to ${to}`)
  }
  process.stdout.write(`Differential (${count}): the next loop across ${pairs}.\n`)
}

// Each interpreter stops at one leaf. The receiver must finish the original expression,
// including the shell's failure branch, without a second call or a repeated event. A Python
// import the machine lacks yields the whole script, whose reply becomes the result.
const quote = 'await tools.sh.exec(`python -c \'print(48 + int(tools.quote("Lisbon")))\'`)'
const quoted = { exitCode: 0, stderr: '', stdout: '55\n' }
for (const [language, source, name, expected] of [
  ['sh', 'echo delayed > status; freight Lisbon || cat status', 'sh.command',
    { exitCode: 0, stderr: 'late\n', stdout: 'delayed\n' }],
  ['py', 'print(48 + int(tools.quote("Lisbon")))', 'quote', quoted],
  ['py', 'import pandas\nprint(pandas.__version__)', 'py.command',
    { exitCode: 1, stderr: 'late\n', stdout: '' }],
  ['js', quote, 'quote', quoted],
  ['js', `return (await tools.js.exec(${JSON.stringify(quote)})).value`, 'quote', quoted],
] as const) {
  const hosts = ['wasm', ...Object.keys(natives)]
  async function drive(host: string, checkpoint?: Uint8Array): Promise<Uint8Array> {
    if (host !== 'wasm') {
      const reply = child.execFileSync(natives[host]!, ['--manual', language, source], {
        input: checkpoint ?? new Uint8Array(), maxBuffer: 9 << 20, timeout: 10000,
      })
      if (!checkpoint) {
        const end = reply.indexOf(10)
        assert.equal(reply.toString('utf8', 0, end), name)
        return reply.subarray(end + 1)
      }
      assert.deepEqual(JSON.parse(reply.toString()), expected, `${language} on ${host}`)
      return new Uint8Array()
    }
    await using box = await Runtime.create({ tools: [javascript(), fs(), sh(), python()] })
    const cell = checkpoint ? box[language].restore({ checkpoint }) : box[language].spawn(source)
    try {
      const wait = await cell.next()
      assert.equal(wait?.pending.length, 1)
      const call = wait!.pending[0]!
      assert.equal(call.type === 'tool' && call.name, name)
      if (!checkpoint) return await cell.checkpoint()
      assert.deepEqual(wait!.events, [])
      assert.throws(() => cell.reject({ id: call.id + 1, message: 'late' }), { code: 'unknown-call' })
      const reply = name.endsWith('.command') ? { status: 1, stderr: 'late\n' } : '7'
      cell.resolve({ id: call.id, value: reply })
      assert.equal(await cell.next(), undefined)
      assert.equal(cell.result?.status, 'ok')
      assert.deepEqual(cell.result.value, expected)
      return new Uint8Array()
    } finally {
      cell.close()
    }
  }
  for (const from of hosts) {
    const checkpoint = await drive(from)
    assert.ok(checkpoint.length > 0)
    for (const to of hosts) await drive(to, checkpoint)
  }
  process.stdout.write(`Differential (${count}): ${language} ${name} checkpoint across ${pairs}.\n`)
}

// Every SDK refuses another release's checkpoint before it runs anything, with one error that
// names the field that differs. The header follows specs/core/010-versioning.
{
  await using box = await Runtime.create({ tools: [javascript(), sh()] })
  const saved: Record<string, Uint8Array> = {}
  for (const [language, source] of [['js', 'await tools.quote(1)'], ['sh', 'quote 1']] as const) {
    using cell = box[language].spawn(source)
    await cell.next()
    saved[language] = await cell.checkpoint()
  }
  const reseal = (bytes: Uint8Array) => {
    const end = bytes.length - 32
    bytes.set(crypto.createHash('sha256').update(bytes.subarray(0, end)).digest(), end)
    return bytes
  }
  const variants = (bytes: Uint8Array) => {
    const copy = () => {
      const out = bytes.slice()
      return { out, view: new DataView(out.buffer) }
    }
    const format = copy()
    format.view.setUint8(3, 0x34)
    const spec = copy()
    spec.view.setUint32(4, spec.view.getUint32(4, true) + 1, true)
    const engine = copy()
    engine.view.setUint8(8, engine.view.getUint8(8) ^ 1)
    return { fingerprint: reseal(engine.out), format: format.out, 'spec-version': reseal(spec.out) }
  }
  const refuse = (host: string, language: string, bytes: Uint8Array) => {
    if (host !== 'wasm')
      return child.execFileSync(natives[host]!, ['--incompatible', language], {
        input: bytes, maxBuffer: 9 << 20, timeout: 10000,
      }).toString()
    try {
      box[language as 'js' | 'sh'].restore({ checkpoint: bytes }).close()
      return 'resumed'
    } catch (error) {
      return (error as { reason?: string }).reason ?? String(error)
    }
  }
  for (const [language, bytes] of Object.entries(saved))
    for (const [reason, changed] of Object.entries(variants(bytes)))
      for (const host of ['wasm', ...Object.keys(natives)])
        assert.equal(refuse(host, language, changed), reason, `${language} ${reason} on ${host}`)
  process.stdout.write(`Differential (${count}): each SDK names why it refuses a checkpoint.\n`)
}

// The second call wins even on replay. Sorting the tape by ID would let the first win.
{
  const source = `const r = Math.random()
const a = tools.a(1)
const b = tools.b('x').catch(error => error.message)
const first = await Promise.race([a,b])
text(JSON.stringify([first, await a, await b, Date.now(), await tools.c(), r]))`
  const deterministic = { seed: 9, startedAt: 1000 }
  const cell = os.js.spawn(source, { deterministic, id: 'replay-1', typescript: false })
  cell.reject({ id: 2, message: 'no' })
  cell.resolve({ id: 1, now: 2000, value: 5 })
  const answers = cell.takeAnswers()
  const end = describe(cell.resolve({ id: 3, value: 42 }))
  cell.close()
  // A clock read records host time, distinct from the answer's delivery time.
  const clock = answers[2]
  assert.ok(clock?.call.type === 'clock' && 'value' in clock && Array.isArray(clock.value))
  assert.ok(end.startsWith(`ok[]text:["no",5,"no",${clock.value[0]![0]},42,`), end)
  const again = os.js.spawn(source, { answers, deterministic, id: 'replay-1', typescript: false })
  const line = describe(again.state) + describe(again.resolve({ id: 3, value: 42 }))
  again.close()
  assert.equal(line, `waiting[3,]${end}`)
  const env = { ...process.env, ZEMBED_DETERMINISTIC: '9:1000' }
  const input = JSON.stringify(answers)
  for (const path of Object.values(natives)) {
    const [replayed, recorded] = child
      .execFileSync(path, ['--replay', source], { env, input, timeout: 10000 })
      .toString()
      .split('\n')
    assert.equal(replayed, line, path)
    // Rust and Swift record the replayed answers, then their answer to c, which had no argument.
    const c = { call: { id: 3, input: null, name: 'c', omitted: true, type: 'tool' }, value: 42 }
    if (path !== zig) assert.deepStrictEqual(JSON.parse(recorded!), [...answers, c])
  }
  process.stdout.write(`Differential (${count}): TypeScript answers replay in every SDK.\n`)
}

// A refused turn must leave the session available to run the same source with js.
const source = 'text(42)'
const stop = "store('checkpoint', 42); throw new Error('oops')"
const session = os.js.session.create()
try {
  await assert.rejects(session.exec(source, { tools: [] }), { code: 'denied' })
  assert.deepEqual(await session.exec(source, { tools: ['js'] }), {
    status: 'ok', output: [{ type: 'text', text: '42' }], logs: [], stored: {},
  })
  // A failed turn still reports the writes the session keeps.
  const failed = await session.exec(stop)
  assert.equal(failed.status, 'failed')
  assert.deepEqual(failed.stored, { checkpoint: 42 })
  assert.deepEqual((await session.exec("text(load('checkpoint'))")).output, [
    { type: 'text', text: '42' },
  ])
} finally {
  session.close()
}

// One write plus n - 1 reads leaves either zero or one slot for the last batch.
for (const n of [256, 255]) {
  const script = `
    await tools.fs.writeText({path:'seed${n}', text:'ok'})
    for (let i = 1; i < ${n}; i++) await tools.fs.readText({path:'seed${n}'})
    text('before')
    const calls = Array.from({length:${257 - n}}, () =>
      tools.fs.writeText({path:'partial', text:'bad'}))
    text('after')
    await Promise.all(calls)`
  for (const path of Object.values(natives))
    child.execFileSync(path, ['--admission', source, script], { input: '', timeout: 10000 })
  await using box = await Runtime.create()
  assert.deepEqual(await box.js.exec(script), {
    status: 'limited', limit: 'operations', output: [{ type: 'text', text: 'before' }], logs: [],
    stored: {},
  })
  assert.equal((await box.fs.writeText('partial', 'ok')).status, 'committed')
}
process.stdout.write(`Differential (${count}): session grants and two action budget boundaries.\n`)

// Every run kind on every host reads the runtime's clock and random sources.
{
  const source = 'text([Date.now(), performance.now(), Math.random(), new Date().getTime()])'
  await using box = await Runtime.create({
    clock: { monotonic: () => 17, wall: () => 1234 },
    random: { bytes: (n) => new Uint8Array(n).fill(9), number: () => 0.25 },
    tools: [javascript()],
  })
  const fresh = await box.js.exec(source)
  const cell = box.js.spawn(source)
  const session = box.js.session.create()
  const turn = await session.exec(source)
  session.close()
  const event = cell.state.events[0]
  const texts = [fresh.output[0], event, turn.output[0]].map((item) =>
    item?.type === 'text' ? item.text : '')
  const line = texts.join('|')
  assert.equal(line, Array(3).fill('[1234,0,0.25,1234]').join('|'))
  for (const path of Object.values(natives))
    assert.equal(child.execFileSync(path, ['--sources', source], { encoding: 'utf8', input: '', timeout: 60000 }), line)
  process.stdout.write(`Differential (${count}): clock and random sources in every run kind.\n`)
}

// A native build links one image, so it refuses a library it lacks before a cell runs.
// The Wasm host loads the Intl and Temporal module on demand instead.
{
  const cases = [
    { lib: ['esnext'], native: 'undefined', wasm: 'undefined' },
    { lib: ['esnext', 'esnext.intl'], native: 'unsupported', wasm: 'object' },
    { lib: ['esnext.temporal'], native: 'unsupported', wasm: 'object' },
    { lib: ['node'], native: 'unsupported', wasm: 'undefined' },
  ] as const
  for (const entry of cases) {
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--lib', ...entry.lib], { encoding: 'utf8', input: '', timeout: 60000 })
      assert.equal(answer, entry.native, `${path}: ${entry.lib.join(',')}`)
    }
    await using box = await Runtime.create({ tools: [javascript({ lib: entry.lib })] })
    assert.deepEqual((await box.js.exec('text(typeof Intl)')).output, [
      { type: 'text', text: entry.wasm },
    ])
  }
  process.stdout.write(`Differential (${count}): ${cases.length} library selections.\n`)
}

// The core decides these rules, so every SDK on the C ABI reports them alike: a handler's own
// "Limit" message stays an action error, every read of a cell's result repeats it, and a
// store names its machine `default`. Rust and Swift also refuse a tool that mixes sync and
// async actions, which the TypeScript and Zig APIs cannot express, and report the image's
// libraries. The Zig SDK skips the case: its result transfers ownership once.
{
  await using box = await Runtime.create({
    tools: [javascript(), tool({ name: 't', actions: { a: () => { throw new Error('Limit') } } })],
  })
  const message = await box.t.a().then(
    () => 'none',
    (error: Error & { code?: string }) => error.code ?? `action:${error.message}`,
  )
  const cell = box.js.spawn('text(1)')
  for await (const _ of cell) assert.fail('Unexpected pass.')
  const texts = [cell.result, cell.result].map((run) =>
    run?.output[0]?.type === 'text' ? run.output[0].text : 'none')
  cell.close()
  await using stored = await Runtime.create({ store: memory() })
  const line = `message:${message}|result:${texts.map((text) => `${text},`).join('')}|id:${stored.id}|`
  assert.equal(line, 'message:action:Limit|result:1,1,|id:default|')
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--rules'], { encoding: 'utf8', input: '', timeout: 60000 }),
      `${line}mixed:unsupported|libraries:esnext`,
      path,
    )
  // A snapshot while the host still runs one of the cell's calls fails as busy. Rust's
  // `&mut` borrow and Zig's blocking `next` rule it out at compile time.
  let seen = 'none'
  const holder: { cell?: ReturnType<typeof box.js.spawn> } = {}
  await using busy = await Runtime.create({
    tools: [javascript(), tool({ name: 't', actions: { wait: () => {
      try { holder.cell?.snapshot() } catch (error) { seen = (error as { code: string }).code }
      return 1
    } } })],
  })
  holder.cell = busy.js.spawn('text(await tools.t.wait())')
  for await (const _ of holder.cell) assert.fail('Unexpected pass.')
  holder.cell.close()
  assert.equal(`busy:${seen}`, 'busy:busy')
  if (swift)
    assert.equal(child.execFileSync(swift, ['--busy'], { encoding: 'utf8', input: '', timeout: 60000 }), 'busy:busy')
  process.stdout.write(`Differential (${count}): core rules for results, ids, tools and snapshots.\n`)
}

// The core owns the text of a failed call, and each SDK on the C ABI forwards only its host's
// outcome. An action that throws a plain error reads as the core's `Tool failed`, while an
// action error keeps its own message. Rust's action errors always carry a message, and the Zig
// SDK is the core's own API, so both skip the case.
{
  await using box = await Runtime.create({
    tools: [
      javascript(),
      tool({
        actions: {
          fail: () => { throw new Error('private') },
          late: () => { throw new Errors.ActionError('late') },
        },
        name: 't',
      }),
    ],
  })
  const run = await box.js.exec(
    'text([await tools.t.fail().catch((e) => e.message), await tools.t.late().catch((e) => e.message)])',
  )
  const line = `failed:${run.output[0]?.type === 'text' ? run.output[0].text : 'none'}|`
  assert.equal(line, 'failed:["Tool failed","late"]|')
  if (swift)
    assert.equal(
      child.execFileSync(swift, ['--replies'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
    )
  process.stdout.write(`Differential (${swift ? 2 : 1}): the core's text for a failed call.\n`)
}

// The core refuses a cell option it cannot apply and a limit outside 0 to 2^32 - 1, so every
// SDK on the C ABI refuses alike. A turn keeps its session's heap, so it refuses memoryBytes.
// Rust and Swift type their options, so they check only the range. Every SDK names the
// refusals from the contract's `errors` table: a cell call reads a policy as `invalid-json`
// and a range as `limit`.
{
  await using box = await Runtime.create({ tools: [javascript()] })
  const attempt = (run: () => { close(): void }) => {
    try {
      run().close()
      return 'ok'
    } catch (error) {
      return (error as { code?: string }).code ?? 'other'
    }
  }
  const session = box.js.session.create()
  const policies = [
    attempt(() => box.js.spawn('text(1)', { bogus: 1 } as never)),
    attempt(() => session.spawn('text(1)', { limits: { memoryBytes: 4 << 20 } } as never)),
  ]
  session.close()
  const limits = [2 ** 32, 2 ** 32 - 1].map((slice) =>
    attempt(() => box.js.spawn('text(1)', { limits: { slice } })))
  assert.deepEqual([...policies, ...limits], ['invalid-json', 'invalid-json', 'limit', 'ok'])
  const line = `limits:${limits.join(',')}|`
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--limits'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count - 1}): a cell's policy and limit refusals.\n`)
}

// The core refuses a runtime's, a view's or a run's option it does not know and a limit that is
// not a whole number, so TypeScript forwards what its caller passed. Rust and Swift type their
// options. The core also refuses a host's file time that is not finite or lies past the year
// 2262, which every SDK sends in its own unit.
{
  const code = async (run: () => unknown) => {
    try {
      const value = (await run()) as { [Symbol.asyncDispose]?: () => Promise<void> }
      await value?.[Symbol.asyncDispose]?.()
      return 'ok'
    } catch (error) {
      return (error as { code?: string }).code ?? 'other'
    }
  }
  await using box = await Runtime.create({ files: { '/work/a': 'a' }, tools: [fs(), javascript()] })
  const options = [
    await code(() => Runtime.create({ bogus: 1, tools: [javascript()] } as never)),
    await code(() => Runtime.create({ limits: { fuel: 1.5 }, tools: [javascript()] })),
    await code(() => Runtime.create({ tools: [javascript({ limits: { memoryBytes: 1 << 19 } })] })),
    await code(() => box.scope({ bogus: 1 } as never)),
    await code(() => box.scope({ permissions: { bogus: [] } } as never)),
    await code(() => box.scope({ limits: { memoryBytes: NaN } })),
    await code(() => box.js.exec('text(1)', { bogus: 1 } as never)),
    await code(() => box.js.exec('text(1)', { limits: { fuel: 1.5 } })),
    await code(() => box.js.exec('text(1)', { limits: { fuel: 1_000_000 } })),
  ]
  assert.deepEqual(options, [
    'unsupported', 'limit', 'unsupported',
    'unsupported', 'unsupported', 'limit',
    'unsupported', 'limit', 'ok',
  ])
  const times: string[] = []
  for (const seconds of [NaN, 9.3e9, 9.2e9]) times.push(await code(() => box.fs.utimes('a', seconds, 0)))
  const line = `times:${times.map((item) => item === 'invalid-range' ? 'refused' : item).join(',')}|`
  assert.equal(line, 'times:refused,refused,ok|')
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--times'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count - 1}): option keys, limit values and file times.\n`)
}

// Every SDK names a status's error from the contract's `errors` table, which `repo abi`
// writes into each SDK. One status of each fold: a file status, `exists`, an image, a policy a
// runtime call reads as `unsupported`, a range a cell call reads as `limit`, a damaged snapshot
// a cell call reads as `restore`, two cell-only statuses, a spawn and a restore below the heap
// floor, and a finished cell's snapshot. Rust once named the last three `Open`, `Restore` and
// `Snapshot`. TypeScript raises a runtime call's
// code as `Runtime.HostError` and a cell call's as `Errors.HostError`, as Rust's `HostError`
// and `Error` do.
{
  const named = async (run: () => unknown) => {
    try {
      await run()
      return 'ok'
    } catch (error) {
      const { code } = error as { code?: string }
      if (error instanceof Runtime.HostError) return `host:${code}`
      return error instanceof Errors.HostError ? `cell:${code}` : 'other'
    }
  }
  const text = (value: string) => new TextEncoder().encode(value)
  await using box = await Runtime.create({
    files: { '/work/a': 'a', '/work/b': 'b' },
    tools: [fs(), javascript()],
  })
  const done = box.js.spawn('text(1)')
  const waiting = box.js.spawn('text(await tools.a())')
  const snapshot = waiting.snapshot()
  waiting.close()
  const floor = { memoryBytes: (1 << 20) - 1 }
  const seen = [
    await named(() => box.fs.readText('missing')),
    await named(() => box.fs.copyFile('a', 'b', { exclusive: true })),
    await named(() => Image.validate(text('not an image'))),
    await named(() => Runtime.create({ tools: [javascript({ limits: { memoryBytes: 1 << 19 } })] })),
    await named(() => box.js.spawn('text(1)', { limits: { slice: 2 ** 32 } })),
    await named(() => box.js.restore({ snapshot: text('not a snapshot') })),
    await named(() => done.proceed()),
    await named(() => done.resolve({ id: 1, value: null })),
    await named(() => box.js.spawn('text(1)', { limits: floor })),
    await named(() => box.js.restore({ limits: floor, snapshot })),
    await named(() => done.snapshot()),
  ]
  done.close()
  assert.deepEqual(seen, [
    'host:not-found', 'host:exists', 'host:invalid-image', 'host:unsupported',
    'cell:limit', 'cell:restore', 'cell:not-paused', 'cell:unknown-call',
    'cell:limit', 'cell:limit', 'cell:not-paused',
  ])
  const codes = seen.map((item) => item.slice(item.indexOf(':') + 1))
  const cased = (code: string, first: boolean) =>
    code.replace(/(^|-)([a-z])/g, (_, dash: string, letter: string) =>
      dash || first ? letter.toUpperCase() : letter)
  const expected = [
    [rust, codes.map((code) => cased(code, true))],
    ...(swift ? [[swift, codes.map((code) => cased(code, false))] as const] : []),
  ] as const
  for (const [path, names] of expected)
    assert.equal(
      child.execFileSync(path, ['--errors'], { encoding: 'utf8', input: '', timeout: 60000 }),
      `errors:${names.join(',')}|`,
      path,
    )
  process.stdout.write(`Differential (${count - 1}): error names from the contract's errors table.\n`)
}

// The core ends a cancelled run with its own result: no output, logs or stored values, and a
// tool's late reply changes nothing. TypeScript aborts during a call, and Rust and Swift
// cancel before the first step.
{
  const controller = new AbortController()
  await using box = await Runtime.create({
    tools: [
      javascript(),
      tool({
        actions: {
          hold: () => {
            controller.abort()
            return new Promise(() => {})
          },
        },
        name: 'clock',
      }),
    ],
  })
  const run = await box.js.exec("text('started'); await tools.clock.hold(); text('late')", {
    signal: controller.signal,
  })
  assert.deepEqual(run, { logs: [], output: [], status: 'cancelled', stored: {} })
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--cancel'], { encoding: 'utf8', input: '', timeout: 60000 }),
      'cancel:cancelled|',
      path,
    )
  process.stdout.write(`Differential (${count - 1}): the core's cancelled result.\n`)
}

// The core lends a session to one turn at a time. Another turn waits as busy, a finished
// manual turn returns the session, and releasing a waiting turn closes the session. Rust and
// Swift borrow or own their turns, so they check only the release.
{
  const code = (run: () => unknown) => {
    try {
      run()
      return 'ok'
    } catch (error) {
      return (error as { code?: string }).code ?? 'other'
    }
  }
  await using box = await Runtime.create({ tools: [javascript()] })
  const session = box.js.session.create()
  const cell = session.spawn("text(await tools.ask('a'))")
  const seen = [
    code(() => session.spawn('text(1)')),
    await session.exec('text(1)').then(() => 'ok', (error: { code?: string }) => error.code),
  ]
  cell.close()
  seen.push(code(() => session.spawn('text(1)')), code(() => session.close()))
  const other = box.js.session.create()
  other.spawn('text(1)')
  seen.push(code(() => other.spawn('text(2)')))
  other.close()
  assert.deepEqual(seen, ['busy', 'busy', 'closed', 'ok', 'ok'])
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--abandoned-turn'], { encoding: 'utf8', input: '', timeout: 60000 }),
      'session:closed|',
      path,
    )
  process.stdout.write(`Differential (${count - 1}): a session lent to one turn.\n`)
}

// A call from inside a host callback reaches the core, which refuses it as busy. Rust's step
// lock lets its holding thread call again, so its callback reaches the core too. A worker that
// waited on its own lock would fail the bounded wait.
{
  const holder: { box?: Runtime; seen?: string } = {}
  await using box = await Runtime.create({
    clock: {
      monotonic: () => 1,
      wall: () => {
        try {
          holder.box?.js.spawn('text(1)').close()
          holder.seen ??= 'ok'
        } catch (error) {
          holder.seen ??= (error as { code?: string }).code ?? 'other'
        }
        return 77
      },
    },
    tools: [javascript()],
  })
  holder.box = box
  // A manual cell runs its first slice inside `spawn`, which Rust's step lock guards.
  const cell = box.js.spawn('text(Date.now())')
  assert.deepEqual([cell.state.events, holder.seen], [[{ text: '77', type: 'text' }], 'busy'])
  cell.close()
  for (const [path, name] of [[rust, 'Busy'], ...(swift ? [[swift, 'busy']] : [])])
    assert.equal(
      child.execFileSync(path, ['--reentrant'], { encoding: 'utf8', input: '', timeout: 60000 }),
      `reentrant:77,${name}|`,
      path,
    )
  process.stdout.write(`Differential (${count - 1}): a reentrant call refuses as busy.\n`)
}

// The core bounds what a JavaScript store returns and names the refusal of each exchange.
{
  const outcome = async (store: ReturnType<typeof memory>) => {
    try {
      await using _box = await Runtime.create({ store })
      return 'ok'
    } catch (error) {
      return (error as { code?: string }).code ?? 'other'
    }
  }
  const base = memory()
  const seen = [
    await outcome({ ...base, load: async () => ({ head: new Uint8Array(4097), token: 't' }) }),
    await outcome({ ...base, compareExchange: async () => ({ status: 'conflict' as const }) }),
    await outcome({ ...base, compareExchange: async () => ({ status: 'uncertain' as const }) }),
    await outcome(memory()),
  ]
  assert.deepEqual(seen, ['corrupt', 'already-exists', 'uncertain', 'ok'])
  process.stdout.write('Conformance-tested: store bounds and exchange outcomes.\n')
}

// A backend that answers later reaches the core's answer table, so every SDK sends the
// backend the same requests in the same order, and each write runs once. The host's call,
// the guest's call and a refusal that lands later each wait for their answer.
{
  const files = new Map([['/a.ts', 'A'], ['/c.ts', 'C']])
  const calls: string[] = []
  const later = async <T>(call: string, answer: () => T) => {
    calls.push(call)
    await new Promise((resolve) => setTimeout(resolve, 1))
    return answer()
  }
  const missing = () => {
    throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
  }
  const backend = {
    list: (path: string) => later(`list ${path}`, () =>
      [...files.keys()].map((name) => ({ name: name.slice(1), type: 'file' as const }))),
    mkdir: (path: string) => later(`mkdir ${path}`, missing),
    read: (path: string) => later(`read ${path}`, () =>
      new TextEncoder().encode(files.get(path) ?? missing())),
    remove: (path: string) => later(`remove ${path}`, missing),
    rename: (path: string) => later(`rename ${path}`, missing),
    stat: (path: string) => later(`stat ${path}`, () => {
      if (path === '/') return { size: 0, type: 'directory' as const }
      if (path === '/locked') throw Object.assign(new Error('EBUSY'), { code: 'EBUSY' })
      return { size: (files.get(path) ?? missing()).length, type: 'file' as const }
    }),
    write: (path: string, data: Uint8Array) => later(`write ${path}`, () =>
      void files.set(path, new TextDecoder().decode(data))),
  }
  await using box = await Runtime.create({
    cwd: '/repo',
    tools: [javascript(), fs({ mounts: { '/repo': backend } })],
  })
  const read = await box.fs.readFile('a.ts', 'utf8')
  await box.fs.writeFile('b.ts', 'B')
  const guest = await box.js.exec(
    "text(await tools.fs.readFile('b.ts', 'utf8') + await tools.fs.readFile('c.ts', 'utf8'))",
  )
  const text = guest.output[0]?.type === 'text' ? guest.output[0].text : 'none'
  const locked = await box.fs.stat('locked').then(
    () => 'none',
    (error: { code: string }) => error.code,
  )
  assert.equal(calls.filter((call) => call === 'write /b.ts').length, 1)
  const line = `a:${read}|guest:${text}|locked:${locked}|calls:${calls.join(',')}`
  assert.match(line, /^a:A\|guest:BC\|locked:busy\|calls:/)
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--async-backend'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): a backend that answers later.\n`)
}

// The shell, Python and a guest's nested scripts wait on a read-only backend that answers later,
// and every SDK sends it the same requests. A write before the read lands once, though the run repeats after a load.
{
  const files = new Map([['/a.ts', 'A'], ['/c.ts', 'C']])
  const calls: string[] = []
  const later = async <T>(call: string, answer: () => T) => {
    calls.push(call)
    await new Promise((resolve) => setTimeout(resolve, 1))
    return answer()
  }
  const missing = () => {
    throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
  }
  const backend = {
    list: (path: string) => later(`list ${path}`, () =>
      [...files.keys()].map((name) => ({ name: name.slice(1), type: 'file' as const }))),
    read: (path: string) => later(`read ${path}`, () =>
      new TextEncoder().encode(files.get(path) ?? missing())),
    stat: (path: string) => later(`stat ${path}`, () => {
      if (path === '/') return { size: 0, type: 'directory' as const }
      return { size: (files.get(path) ?? missing()).length, type: 'file' as const }
    }),
  }
  await using box = await Runtime.create({
    cwd: '/repo',
    tools: [javascript(), sh(), python(), fs({ mounts: { '/repo': backend } })],
  })
  const shell = await box.sh.exec('echo sh >> /work/log; cat a.ts; nosuch; echo $? >> /work/log')
  // A guest's nested shell and Python wait on the unloaded file as the host's do.
  const guest = await box.js.exec(
    `const s = await tools.sh.exec('cat a.ts; nosuch'); const p = await tools.py.exec("print(open('c.ts').read(), end='')"); text(s.stdout + s.exitCode + p.stdout)`,
  )
  const text = guest.output[0]?.type === 'text' ? guest.output[0].text : 'none'
  const py = await box.py.exec(
    "open('/work/log', 'a').write('py\\n')\nprint(open('c.ts').read() + input(), end='')",
    { stdin: '!' },
  )
  const log = await box.fs.readFile('/work/log', 'utf8')
  const flat = (text: string) => text.replaceAll('\n', '/')
  const line = [
    `sh:${shell.exitCode}:${flat(shell.stdout)}:${flat(shell.stderr)}`,
    `guest:${text}`,
    `py:${py.exitCode}:${flat(py.stdout)}`,
    `log:${flat(log)}`,
    `calls:${calls.join(',')}`,
  ].join('|')
  assert.match(line, /^sh:0:A:sh: line 1: nosuch: command not found\/\|guest:A127C\|py:0:C!\|log:sh\/127\/py\/\|/)
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--lazy-script'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): a shell, Python and a guest's scripts that wait on lazy files.\n`)
}

// A manual cell on the Node image stops inside a synchronous call. A `readFileSync` whose
// backend answer has not landed waits on `fs.load`, which `next()` settles, and a sync action
// that no handler supplies waits on the host. A checkpoint at that stop resumes the call under
// the same operation ID, and the append before it lands once. The workers run on the default
// image, so only those that `ZEMBED_NODE_PARITY` names, separated by commas, join the case.
{
  const files = new Map([['/a.ts', 'A']])
  const later = async <T>(answer: () => T) => {
    await new Promise((resolve) => setTimeout(resolve, 1))
    return answer()
  }
  const missing = () => {
    throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
  }
  const backend = {
    list: (_: string) => later(() => [{ name: 'a.ts', type: 'file' as const }]),
    read: (path: string) => later(() => new TextEncoder().encode(files.get(path) ?? missing())),
    stat: (path: string) => later(() => {
      if (path === '/') return { size: 0, type: 'directory' as const }
      return { size: (files.get(path) ?? missing()).length, type: 'file' as const }
    }),
    // A checkpoint binds the mount's revision.
    version: 'A',
  }
  const tools = [
    javascript({ lib: ['node'] }),
    fs({ mounts: { '/repo': backend } }),
    tool({ actions: { total: () => 42 }, name: 'ledger', sync: true }),
  ]
  await using box = await Runtime.create({ cwd: '/repo', tools })
  using cell = box.js.spawn(
    `const fs = require('node:fs')
fs.appendFileSync('/work/log', 'w')
const a = fs.readFileSync('a.ts', 'utf8')
const approved = tools.ledger.approve(a)
text(a + approved + tools.ledger.total() + fs.readFileSync('/work/log', 'utf8'))`,
    { id: 'turn-1' },
  )
  const load = cell.state.pending.map((call) => (call.type === 'tool' ? call.name : 'timer')).join()
  const wait = (await cell.next())?.pending[0]
  if (wait?.type !== 'tool') throw new Error('Expected a blocked call.')
  const checkpoint = await cell.checkpoint()
  await using next = await Runtime.create({ cwd: '/repo', tools })
  using resumed = next.js.restore({ checkpoint })
  const again = (await resumed.next())?.pending[0]
  if (again?.type !== 'tool') throw new Error('Expected the blocked call.')
  resumed.resolve({ id: again.id, value: true })
  assert.equal(await resumed.next(), undefined)
  const output = resumed.result?.output[0]
  const text = output?.type === 'text' ? output.text : 'none'
  const same = again.operationId === wait.operationId
  const line = `load:${load}|wait:${wait.name}:${wait.operationId}|same:${same}|output:${text}`
  assert.equal(line, 'load:fs.load|wait:ledger.approve:turn-1/3|same:true|output:Atrue42w')
  const workers = (process.env.ZEMBED_NODE_PARITY ?? '').split(',').filter((path) => path !== '')
  for (const path of workers)
    assert.equal(
      child.execFileSync(path, ['--blocked-sync'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${workers.length + 1}): a synchronous call that waits.\n`)
}

// Each change a writable backend receives carries the operation ID of the guest call that
// makes it: `tools.fs` calls take their call's ID, and a host's own call carries none.
{
  const files = new Map<string, Uint8Array | 'directory'>([['/', 'directory']])
  const seen: string[] = []
  const missing = () => {
    throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
  }
  const parent = (path: string) => path.slice(0, path.lastIndexOf('/')) || '/'
  const backend: Files.Backend = {
    list: (path) =>
      [...files.keys()]
        .filter((key) => key !== '/' && parent(key) === path)
        .map((key) => ({
          name: key.slice(key.lastIndexOf('/') + 1),
          type: files.get(key) === 'directory' ? ('directory' as const) : ('file' as const),
        })),
    mkdir(path, { operationId }) {
      seen.push(`${operationId} mkdir ${path}`)
      files.set(path, 'directory')
    },
    read(path) {
      const value = files.get(path) ?? missing()
      return value === 'directory' ? missing() : value
    },
    remove: (path) => void files.delete(path),
    rename(path, target, { operationId }) {
      seen.push(`${operationId} rename ${path}`)
      files.set(target, files.get(path) ?? missing())
      files.delete(path)
    },
    stat(path) {
      const value = files.get(path) ?? missing()
      return value === 'directory' ? { size: 0, type: 'directory' } : { size: value.length, type: 'file' }
    },
    write(path, data, { operationId }) {
      seen.push(`${operationId} write ${path}`)
      files.set(path, data)
    },
  }
  await using box = await Runtime.create({ tools: [fs({ backend }), javascript()] })
  using cell = box.js.spawn(
    `await tools.fs.writeFile({ path: 'b', data: '2' })
await tools.fs.mkdir({ path: 'd' })
await tools.fs.rename({ path: 'b', dest: 'd/b' })`,
    { id: 'turn-1' },
  )
  assert.equal(await cell.next(), undefined)
  await box.fs.writeFile('e', '5')
  const line = `changes:${seen.join(',')}`
  assert.equal(line, 'changes:turn-1/1 write /b,turn-1/2 mkdir /d,turn-1/3 rename /b, write /e')
  const workers = [rust, zig, ...(swift ? [swift] : [])]
  for (const path of workers)
    assert.equal(
      child.execFileSync(path, ['--operation-ids'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${workers.length + 1}): the operation ID of each backend change.\n`)
}

// A scoped view narrows a script's variables, grants and memory. Its pipes hold an eighth of
// the view's 16 MiB, so 2 MiB passes, one byte more fails the run with `limit`, and the
// write through a link to a read-only file fails at its open. `tail` keeps only its window in
// its pipe, so a 1 MiB window streams 14.9 MB and a 2 MiB window fails with `limit`. The
// view's guest runs a nested script under the same variables, grants and bound, which it reads
// as `Limit`, and git refuses a URL remote, since the shell has no network transport.
{
  await using box = await Runtime.create({
    cwd: '/work/app',
    env: { STAGE: 'prod', TOKEN: 't0' },
    files: { '/work/app/README': '', '/work/etc/hosts': 'kept\n' },
    tools: [javascript(), fs(), sh()],
  })
  const view = box.scope({
    limits: { memoryBytes: 16 << 20 },
    permissions: { env: ['STAGE'], read: ['/work/app', '/work/etc'], write: ['/work/app'] },
  })
  const env = await view.sh.exec(
    'echo "$STAGE:${TOKEN-unset}"; (pwd); ln -s /work/etc/hosts link; echo pwn > link; cat link',
  )
  const at = await view.sh.exec('yes | head -c 2097152 > at; cat at | tail -c 4194304 | wc -c')
  const over = await view.sh.exec('echo >> at; cat at | tail -c 4194304 | wc -c').then(
    () => 'ran',
    (error: Runtime.HostError) => error.code,
  )
  const stream = await view.sh.exec(
    'seq 1 2000000 | tail -c 1048576 | wc -c; seq 1 2000000 | tail -n 2; seq 1 1000000 | tail -n +999999 | wc -l',
  )
  const whole = await view.sh.exec('seq 1 2000000 | tail -c 2097152 | wc -c').then(
    () => 'ran',
    (error: Runtime.HostError) => error.code,
  )
  const nested = await view.js.exec(
    `const s = await tools.sh.exec('echo "$STAGE:\${TOKEN-unset}"; echo pwn > /work/etc/hosts; cd /work/etc && (pwd)')
    const fit = await tools.sh.exec('yes | head -c 1048576 > n; cat n | tail -c 4194304 | wc -c')
    const past = await tools.sh.exec('yes | head -c 2097153 > n; cat n | tail -c 4194304 | wc -c').then(() => 'ran', e => e.message)
    text(s.exitCode + ':' + s.stdout + s.stderr + fit.stdout + past)`,
  )
  const push = await view.sh.exec(
    'export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b; git init -q -b main r && cd r && echo a > f && git add f && git commit -qm a; git push https://api.example.org/r.git main; echo $?',
  )
  const flat = (text: string) => text.replaceAll('\n', '/')
  const guest = nested.output[0]?.type === 'text' ? nested.output[0].text : 'none'
  const line =
    `env:${env.exitCode}:${flat(env.stdout)}:${flat(env.stderr)}|at:${flat(at.stdout)}|over:${over}` +
    `|stream:${flat(stream.stdout)}|whole:${whole}|nested:${flat(guest)}|push:${flat(push.stdout + push.stderr)}`
  assert.equal(
    line,
    'env:0:prod:unset//work/app/kept/:sh: line 1: link: Permission denied/|at:2097152/|over:limit' +
      '|stream:1048576/1999999/2000000/2/|whole:limit' +
      '|nested:0:prod:unset//work/etc/sh: line 1: /work/etc/hosts: Permission denied/1048576/Limit' +
      "|push:128/git: 'remote-https' is not a git command. See 'git --help'./fatal: remote helper 'https' aborted session/",
  )
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--shell-bounds'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): a scoped script's variables, grants, pipe bound and transport.\n`)
}

// A cell's nested scripts borrow half the fuel it holds and repay what they leave, so they
// share its 2,000,000 fuel. The loop needs more than 400,000 alone and fits in 1,000,000. Two
// endless scripts spend 1,000,000 and 500,000, so the loop's loan of at most 250,000 runs out
// and the cell settles an `echo` with what remains. A script sits one level below its cell,
// and a cell 16 levels down stops at its first call, as at a `js.exec`.
{
  const loop = 'i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done'
  await using box = await Runtime.create({
    limits: { fuel: 10_000_000_000 },
    tools: [javascript(), fs(), sh(), python()],
  })
  const alone = async (fuel: number) =>
    box.scope({ limits: { fuel } }).sh.exec(loop).then(
      () => 'ok',
      (error: Runtime.HostError) => error.code,
    )
  const nested = await box.scope({ limits: { fuel: 2_000_000 } }).js.exec(`
    const why = e => e.message
    const a = await tools.sh.exec('while :; do :; done').catch(why)
    const b = await tools.py.exec('while True: pass').catch(why)
    const c = await tools.sh.exec('${loop}').then(() => 'ok', why)
    const d = await tools.sh.exec('echo $((6 * 7))').then(r => r.stdout.trim(), why)
    text([a, b, c, d].join('/'))`)
  // Each cell in the chain starts a copy of itself one level down and passes up its text.
  const depth = await box.js.exec(`
    const chain = \`import * as cell from 'zembed:cell'
    const c = cell.context
    if (c.n > 0) {
      const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
      text(r.status === 'ok' ? r.output[0].text : r.status + ':' + r.limit)
    } else text(await tools.sh.exec('echo sh').then(r => r.stdout.trim(), e => e.message))\`
    const level = async n => {
      const r = await tools.js.exec(chain, { context: { chain, n: n - 1 } })
      return r.status === 'ok' ? r.output[0].text : r.status
    }
    text([await level(15), await level(16)].join('/'))`)
  const first = (run: { output: readonly { type: string; text?: string }[] }) =>
    run.output[0]?.type === 'text' ? run.output[0].text : 'none'
  const line =
    `alone:${await alone(400_000)}/${await alone(1_000_000)}|nested:${first(nested)}|depth:${first(depth)}`
  assert.equal(line, 'alone:limit/ok|nested:Limit/Limit/Limit/42|depth:sh/limited:operations')
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--nested-budget'], { encoding: 'utf8', input: '', timeout: 120000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): nested scripts share their cell's fuel and levels.\n`)
}

// Shell and Python share one stored tree with JavaScript. Each script's edits commit before
// its result or wait leaves, so a new owner reads them with no checkpoint, the takeover fences
// the old owner's next script, and a shell wait resumes once under its journaled operation ID.
// A script's call takes the first leaf number, 2^31.
{
  const store = memory()
  const tools = [javascript(), sh(), python(), fs()]
  await using old = await Runtime.create({ store, tools })
  await old.sh.exec('printf 120 >> n')
  await old.py.exec("v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))")
  using order = old.sh.spawn('printf A >> log; hand build; cat n log', { id: 'turn-1' })
  const first = (await order.next())?.pending[0]
  const operation = first?.type === 'tool' ? first.operationId : 'none'
  const checkpoint = await order.checkpoint()
  // The old owner dies at the pending action without closing.
  await using next = await Runtime.restore({ store, tools })
  const read = await next.js.exec("text(await tools.fs.readFile('n', 'utf8'))")
  const n = read.output[0]?.type === 'text' ? read.output[0].text : 'none'
  const fenced = await old.sh.exec('printf 9 >> n').then(
    () => false,
    (error: { code?: string }) => error.code === 'ownership-lost',
  )
  using resumed = next.sh.restore({ checkpoint })
  const again = (await resumed.next())?.pending[0]
  if (again?.type !== 'tool') throw new Error('Expected a command.')
  resumed.resolve({ id: again.id, value: { status: 0, stdout: 'built\n' } })
  assert.equal(await resumed.next(), undefined)
  const same = again.operationId === operation
  const { exitCode, stdout } = resumed.result?.value as { exitCode: number; stdout: string }
  const result = `${exitCode}:${stdout.replaceAll('\n', '/')}`
  const line = `n:${n}|fenced:${fenced}|operation:${operation}|same:${same}|result:${result}`
  assert.equal(line, 'n:128|fenced:true|operation:turn-1/2147483648|same:true|result:0:built/128A')
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--stored-scripts'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): shell and Python on a store across owners.\n`)
}

// A GitHub repository pins its commit, loads its tree and preloads at an async create in every
// SDK, through the same requests in the same order. The replies are written by hand from
// GitHub's REST and raw APIs, with blob SHAs from `git hash-object`.
{
  const commit = '0123456789abcdef0123456789abcdef01234567'
  const api = 'https://api.github.com/repos/wevm/demo'
  const raw = `https://raw.githubusercontent.com/wevm/demo/${commit}`
  const blob = (path: string, sha: string, size: number) =>
    ({ mode: '100644', path, sha, size, type: 'blob' })
  const person = { date: '2023-11-14T22:13:20Z', email: 'ann@example.com', name: 'Ann' }
  const replies: Record<string, string> = {
    [`${api}/commits/main`]: commit,
    [`${api}/git/trees/${commit}?recursive=1`]: JSON.stringify({
      sha: '4412907cd448bb098cc102634288c71090ba14b0',
      tree: [
        blob('README.md', '45b983be36b73c0788dc9cbcb76cbb80fc7bb057', 3),
        { mode: '040000', path: 'src', sha: '7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92', type: 'tree' },
        blob('src/a.ts', '41715495f45f651e6cf7d38f58a3d512abcfa440', 19),
      ],
      truncated: false,
    }),
    [`${api}/commits?sha=${commit}&per_page=1&page=1`]: JSON.stringify([
      {
        commit: { author: person, committer: person, message: 'Start', tree: { sha: '4412907cd448bb098cc102634288c71090ba14b0' } },
        parents: [{ sha: '3'.repeat(40) }],
        sha: commit,
      },
    ]),
    [`${api}/commits?per_page=1&sha=${'3'.repeat(40)}`]: JSON.stringify([
      {
        commit: { author: person, committer: person, message: 'Older', tree: { sha: '4412907cd448bb098cc102634288c71090ba14b0' } },
        parents: [{ sha: '4'.repeat(40) }],
        sha: '3'.repeat(40),
      },
    ]),
    [`${raw}/README.md`]: 'hi\n',
    [`${raw}/src/a.ts`]: 'export const a = 1\n',
  }
  const asked: string[] = []
  const fetch = async (url: string | URL | Request, init?: RequestInit) => {
    const auth = new Headers(init?.headers).get('authorization')
    asked.push(auth ? `${String(url)} ${auth}` : String(url))
    const body = replies[String(url)]
    return new Response(body ?? 'Not Found', { status: body === undefined ? 404 : 200 })
  }
  const repo = github({ fetch, history: 1, owner: 'wevm', preload: ['*.md'], ref: 'main', repo: 'demo' })
  await using box = await Runtime.create({
    cwd: '/repo',
    tools: [fs({ mounts: { '/repo': repo } }), sh()],
  })
  const readme = (await box.fs.readFile('README.md', 'utf8')).trim()
  const a = (await box.fs.readFile('src/a.ts', 'utf8')).trim()
  const version = (await box.fs.changes('/repo')).version
  const shallow = (await box.fs.readFile('.git/shallow', 'utf8')).trim()
  const log = (await box.sh.exec('git log -1 --format="%an %at %s"; echo hello > README.md; git status --short')).stdout.trim()
  const gone = await Runtime.create({
    tools: [fs({ mounts: { '/gone': github({ fetch, owner: 'wevm', repo: 'gone', token: 't0k' }) } })],
  }).then(
    () => 'none',
    (error: { code: string }) => error.code,
  )
  const line = `readme:${readme}|a:${a}|version:${version}|shallow:${shallow}|log:${log}|gone:${gone}|asked:${asked.join(',')}`
  assert.match(line, /^readme:hi\|a:export const a = 1\|version:0123/)
  assert.match(line, /\|shallow:3{40}\|log:Ann 1700000000 Start\n M README.md\|gone:/)
  for (const path of [rust, ...(swift ? [swift] : [])])
    assert.equal(
      child.execFileSync(path, ['--github'], { encoding: 'utf8', input: '', timeout: 60000 }),
      line,
      path,
    )
  process.stdout.write(`Differential (${count}): a GitHub repository at an async create.\n`)
}

// A live mount fences older claims, replays saved replies and bounds a reader's claim in every
// SDK, against the same worker: one file `/log` at "A" revision 1, a journal keyed by ID, and an
// epoch check before the journal. Every answer lands later.
{
  const binding = { incarnation: 'one', provider: 'local', tenant: 'team', workspace: 'project' }
  const calls: string[] = []
  const journal = new Map<string, { bytes: string; op: string; reply: { bytes: Uint8Array; revision: number } }>()
  let epoch = 0
  let file = { bytes: new TextEncoder().encode('A'), revision: 1 }
  const refuse = (code: string) => Object.assign(new Error(code), { code })
  const worker = {
    binding: async () => binding,
    claim: async (_: typeof binding, grants: { maxBytes: number; read: boolean; write: boolean }) => {
      calls.push(`claim ${grants.read} ${grants.write} ${grants.maxBytes}`)
      return ++epoch
    },
    execute: async (at: number, request: Parameters<Live.Worker['execute']>[1]) => {
      calls.push(`${request.op} ${request.id} ${request.path}`)
      if (at !== epoch) throw refuse('fenced')
      const bytes = new TextDecoder().decode(request.bytes)
      const prior = journal.get(request.id)
      if (prior) {
        if (prior.op === request.op && prior.bytes === bytes) return prior.reply
        throw refuse('conflict')
      }
      if (request.op === 'replace' && request.expectedRevision !== file.revision)
        throw refuse('conflict')
      const base = request.op === 'replace' ? new Uint8Array() : file.bytes
      file = {
        bytes: new Uint8Array([...base, ...request.bytes]),
        revision: file.revision + (request.op === 'read' ? 0 : 1),
      }
      journal.set(request.id, { bytes, op: request.op, reply: file })
      return file
    },
  }
  await using box = await Runtime.create({
    tools: [javascript(), fs({ mounts: { '/w': live({ binding, maxBytes: 16, worker }) } })],
  })
  const code = (promise: Promise<unknown>) =>
    promise.then(() => 'none', (error: { code: string }) => error.code)
  const shown = (reply: { bytes: Uint8Array; revision: number }) =>
    `${new TextDecoder().decode(reply.bytes)}@${reply.revision}`
  const append = (id: string, text: string) =>
    ({ bytes: new TextEncoder().encode(text), id, op: 'append', path: '/w/log' }) as const
  const guest = await box.js.exec(
    "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }",
  )
  const first = await box.fs.claim('/w')
  const one = shown(await first.execute(append('b', 'B')))
  const stale = await code(first.execute({
    bytes: new TextEncoder().encode('X'), expectedRevision: 1, id: 'stale', op: 'replace', path: '/w/log',
  }))
  const second = await box.fs.claim('/w')
  const fenced = await code(first.execute(append('b', 'B')))
  const bulk = (await second.bulk([append('c', 'C'), append('b', 'B')])).map(shown).join(',')
  const reused = await code(second.execute(append('b', 'D')))
  const reader = box.scope({ permissions: { read: ['/w'], write: [] } })
  const denied = await code((await reader.fs.claim('/w')).execute(append('e', 'E')))
  // A worker with only `execute` takes the core's epochs, and the core fences the old session.
  const epochs: number[] = []
  await using plain = await Runtime.create({
    tools: [fs({ mounts: { '/x': live({ binding, maxBytes: 16, worker: {
      execute: async (at: number) => (epochs.push(at), { bytes: new Uint8Array([65]), revision: 1 }),
    } }) } })],
  })
  const old = await plain.fs.claim('/x')
  const current = await plain.fs.claim('/x')
  const core = await code(old.execute({ ...append('x', ''), path: '/x/log' }))
  await current.execute({ ...append('x', ''), path: '/x/log' })
  const text = guest.output[0]?.type === 'text' ? guest.output[0].text : 'none'
  const line = `guest:${text}|first:${one}|stale:${stale}|fenced:${fenced}|bulk:${bulk}` +
    `|reused:${reused}|reader:${denied}|calls:${calls.join(',')}|core:${core},${epochs.join(',')}`
  assert.equal(
    line,
    'guest:Denied|first:AB@2|stale:conflict|fenced:fenced|bulk:ABC@3,AB@2|reused:conflict' +
      '|reader:denied|calls:claim true true 16,append b /log,replace stale /log,' +
      'claim true true 16,append b /log,append c /log,append b /log,append b /log,claim true false 16' +
      '|core:fenced,2',
  )
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(child.execFileSync(path, ['--live'], { encoding: 'utf8', input: '', timeout: 60000 }), line, path)
  process.stdout.write(`Differential (${count}): a live mount's claims and saved replies.\n`)
}

// Operation IDs and a Hand's handoff come from the core, so every SDK names the same calls and
// merges the same edits. The Brain's newer edit to `/main` survives a Hand that left it as the
// base showed, a path both sides changed conflicts, and a base from another revision conflicts.
{
  const backend = {
    list: () => [{ name: 'main', type: 'file' as const }],
    read: (path: string) => {
      if (path !== '/main') throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
      return new TextEncoder().encode('A')
    },
    stat: (path: string) => {
      if (path === '/') return { size: 0, type: 'directory' as const }
      if (path === '/main') return { size: 1, type: 'file' as const }
      throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
    },
    version: 'A',
  }
  const seen: string[] = []
  const ops = tool({
    name: 'ops',
    actions: {
      leaf: (_: unknown, { operationId }) => {
        seen.push(operationId)
        return 1
      },
      nest: async (_: unknown, { operationId, runtime }) => {
        seen.push(operationId)
        return await runtime.ops!.leaf!()
      },
    },
  })
  const mount = () => fs({ mounts: { '/repo': backend } })
  await using brain = await Runtime.create({ cwd: '/repo', tools: [javascript(), mount(), ops] })
  await using hand = await Runtime.create({ cwd: '/repo', tools: [mount()] })
  await brain.js.exec(
    'await tools.ops.leaf(); await tools.js.exec("await tools.ops.leaf()"); await tools.ops.nest()',
    { id: 'turn-1' },
  )
  const shown = (applied: { paths: readonly string[]; status: string; version?: string }) =>
    `${applied.status}:${applied.paths.join(',')}@${applied.version ?? ''}`
  await brain.fs.writeFile('main', 'brain-v1')
  const base = await brain.fs.changes('/repo')
  const start = shown(await hand.fs.apply('/repo', base, { base: await hand.fs.changes('/repo') }))
  await brain.fs.writeFile('main', 'brain-v2')
  await hand.fs.writeFile('result', 'passed')
  const applied = shown(await brain.fs.apply('/repo', await hand.fs.changes('/repo'), { base }))
  const main = await brain.fs.readFile('main', 'utf8')
  await hand.fs.writeFile('main', 'hand')
  const clash = shown(await brain.fs.apply('/repo', await hand.fs.changes('/repo'), { base }))
  const moved = { ...base, version: 'B' }
  const stale = shown(await brain.fs.apply('/repo', await hand.fs.changes('/repo'), { base: moved }))
  const line = `ops:${seen.join(',')}|start:${start}|apply:${applied}|main:${main}` +
    `|clash:${clash}|stale:${stale}`
  assert.equal(
    line,
    'ops:turn-1/1,turn-1/2/1,turn-1/3,turn-1/3/1|start:committed:/main@A' +
      '|apply:committed:/result@A|main:brain-v2|clash:conflict:/main@A|stale:conflict:@A',
  )
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(child.execFileSync(path, ['--handoff'], { encoding: 'utf8', input: '', timeout: 60000 }), line, path)
  process.stdout.write(`Differential (${count}): operation IDs and a Hand's handoff.\n`)
}

// A read-only backend's modes, times and links show through the overlay, and a renamed base
// directory loads none of its files, in every SDK. The backend stamps every entry at
// 1,700,000,000,000 ms, and the expected line is derived by hand.
{
  const files = new Map([
    ['/latest', 'sql/q.sql'],
    ['/sql/deep/c.sql', 'select 2;'],
    ['/sql/q.sql', 'select 1;'],
  ])
  const directories = new Set(['/', '/sql', '/sql/deep'])
  const modes = new Map([['/sql', 0o750], ['/sql/q.sql', 0o755]])
  let reads = 0
  const missing = () => {
    throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
  }
  const type = (path: string) =>
    directories.has(path) ? 'directory' as const : path === '/latest' ? 'symlink' as const : 'file' as const
  const backend = {
    list: (path: string) =>
      [...directories, ...files.keys()]
        .filter((key) => key !== '/' && (key.slice(0, key.lastIndexOf('/')) || '/') === path)
        .map((key) => ({ name: key.slice(key.lastIndexOf('/') + 1), type: type(key) })),
    read: (path: string) => {
      reads += 1
      return new TextEncoder().encode(files.get(path) ?? missing())
    },
    stat: (path: string) => {
      if (!directories.has(path) && !files.has(path)) missing()
      const size = files.get(path)?.length ?? 0
      return { mode: modes.get(path), mtimeMs: 1_700_000_000_000, size, type: type(path) }
    },
    version: 'v1',
  }
  await using box = await Runtime.create({
    cwd: '/repo',
    tools: [sh(), fs({ mounts: { '/repo': backend } })],
  })
  const q = await box.fs.stat('sql/q.sql')
  const latest = [
    (await box.fs.lstat('latest')).mode.toString(8),
    await box.fs.readlink('latest'),
    await box.fs.readFile('latest', 'utf8'),
  ]
  await box.fs.chmod('sql/q.sql', 0o600)
  const chmod = (await box.fs.stat('sql/q.sql')).mode.toString(8)
  reads = 0
  await box.fs.rename('sql', 'queries')
  const before = reads
  await box.fs.readFile('queries/deep/c.sql', 'utf8')
  await box.fs.writeFile('/work/todo', 'ship')
  await box.fs.symlink('/work/todo', 'todo')
  const todo = await box.fs.readFile('todo', 'utf8')
  const exdev = await box.fs.rename('queries', '/work/q').then(
    () => 'none',
    (error: { code: string }) => error.code,
  )
  const shell = await box.sh.exec('mv queries/deep queries/inner && ls queries')
  const edits = await box.fs.changes('/repo')
  const entries = (record: Readonly<Record<string, unknown>> = {}, join: string) =>
    Object.entries(record).map(([key, value]) =>
      `${key}${join}${typeof value === 'number' ? value.toString(8) : String(value)}`).join(',')
  const line = [
    `q:${q.mode.toString(8)}:${q.mtimeMs}`,
    `latest:${latest.join(':')}`,
    `chmod:${chmod}`,
    `reads:${before},${reads}`,
    `todo:${todo}`,
    `exdev:${exdev}`,
    `sh:${shell.exitCode}:${shell.stdout.replaceAll('\n', '/')}`,
    `files:${Object.keys(edits.files).join(',')}`,
    `deleted:${edits.deleted.join(',')}`,
    `links:${entries(edits.links, '>')}`,
    `modes:${entries(edits.modes, ':')}`,
    `moved:${entries(edits.moved, '<')}`,
  ].join('|')
  assert.equal(
    line,
    'q:100755:1700000000000|latest:120777:sql/q.sql:select 1;|chmod:100600|reads:0,1|todo:ship' +
      '|exdev:cross-device|sh:0:inner/q.sql/|files:/queries/q.sql|deleted:/queries/deep,/sql' +
      '|links:/todo>/work/todo|modes:/queries/q.sql:600|moved:/queries</sql,/queries/inner</sql/deep',
  )
  for (const path of [rust, zig, ...(swift ? [swift] : [])])
    assert.equal(child.execFileSync(path, ['--mount-metadata'], { encoding: 'utf8', input: '', timeout: 60000 }), line, path)
  process.stdout.write(`Differential (${count}): a read-only mount's modes, links and lazy renames.\n`)
}

// A fresh run takes context and bytes, and its messages reach only the event hook.
// A guest child takes context from its parent, and its messages reach the same hook in order.
// A fresh run and a guest child fire timers.
{
  const runs = [
    {
      source: `import * as cell from 'zembed:cell'
        const data = cell.bytes.take('input')
        cell.emit('progress', { length: data.length })
        let again = 'taken'
        try { cell.bytes.take('input') } catch { again = 'refused' }
        text([cell.context.n * 2, Array.from(data), again])`,
      expected: 'message:progress:{"length":3}|text:[42,[1,2,3],"refused"]',
    },
    {
      source: `import * as cell from 'zembed:cell'
        cell.emit('a', cell.context.n)
        const data = cell.bytes.take('input')
        const child = await tools.js.exec(\`import * as cell from 'zembed:cell'
          cell.emit('b', [cell.context, Array.from(cell.bytes.take('b'))])
          const grandchild = await tools.js.exec(\\\`import * as cell from 'zembed:cell'
            let seen = 'none'
            try { cell.bytes.take('b') } catch { seen = 'refused' }
            cell.emit('c', seen)\\\`)
          text(grandchild.status)\`, { bytes: { b: data.subarray(1) }, context: { k: 1 } })
        cell.emit('d', [child.output[0].text, Array.from(data)])
        text('done')`,
      expected:
        'message:a:21|message:b:[{"k":1},[2,3]]|message:c:"refused"|message:d:["ok",[1,2,3]]|text:done',
    },
    {
      // Both runs fire timers, and the parent ends without the 50 ms timer.
      source: `setTimeout(() => text('late'), 50)
        await new Promise((resolve) => setTimeout(resolve, 1))
        const child = await tools.js.exec(
          "await new Promise((resolve) => setTimeout(resolve, 1)); text('nested')")
        text(child.status + ':' + child.output[0].text)`,
      expected: 'text:ok:nested',
    },
  ]
  for (const { source, expected } of runs) {
    let line = ''
    const result = await os.js.exec(source, {
      bytes: { input: new Uint8Array([1, 2, 3]) },
      context: { n: 21 },
      onEvent: (event) => {
        if (event.type === 'message') line += `message:${event.name}:${JSON.stringify(event.data)}|`
      },
    })
    for (const item of result.output) if (item.type === 'text') line += `text:${item.text}`
    assert.equal(line, expected)
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--fresh', source], { encoding: 'utf8', input: '', timeout: 60000 })
      assert.equal(answer, line, path)
    }
  }
  process.stdout.write(`Differential (${count}): inputs, messages and timers in fresh and child runs.\n`)
}

// Python reads and writes the private files, reads stdin and reports exceptions and exit codes
// the same way on every host. The expected lines follow CPython 3.14's output, with /etc outside
// the grants.
{
  const runs = [
    {
      source: `n = sum(int(line) for line in open('data.txt'))
open('out.txt', 'w').write(str(n))
print(n, input(), open('out.txt').read())`,
      expected: '0|7 x 7\n|',
    },
    {
      source: "open('/etc/passwd')",
      expected: '1||Traceback (most recent call last):\n  File "<string>", line 1, in <module>\n' +
        "PermissionError: [Errno 13] Permission denied: '/etc/passwd'\n",
    },
    { source: 'import sys\nprint(sys.argv)\nsys.exit(4)', expected: "4|['-c']\n|" },
  ]
  await using box = await Runtime.create({
    files: { '/work/data.txt': '3\n4\n' },
    tools: [fs(), python()],
  })
  for (const { source, expected } of runs) {
    const result = await box.py.exec(source, { stdin: 'x' })
    assert.equal(`${result.exitCode}|${result.stdout}|${result.stderr}`, expected)
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--python', source], { encoding: 'utf8', input: '', timeout: 60000 })
      assert.equal(answer, expected, path)
    }
  }
  process.stdout.write(`Differential (${count}): Python files, stdin, exceptions and exit codes.\n`)
}

// Python and the shell call a custom tool and fetch through the transport as JavaScript does, on
// an owner's own run and from a cell. The tool echoes its input and refuses "no". The transport
// answers `/hop` with a redirect to `/price`, which holds 21.
{
  const shell = 'market.echo A; market.echo \'{"n":2}\'; market.echo; market.echo no; echo $?\n' +
    'curl -sL https://api.example.org/hop; curl -sS https://evil.example/; echo $?\n' +
    "python3 -c 'print(tools.market.echo([1]))'"
  const source = `import urllib.request
print(tools.market.echo("A"), tools.market.echo({"n": 2}), tools.market.echo())
print(urllib.request.urlopen("https://api.example.org/hop").read())
for call in (lambda: tools.market.echo("no"), lambda: urllib.request.urlopen("https://evil.example/")):
    try: call()
    except Exception as error: print(error)`
  const shellOut = 'A\n{"n":2}\n1\n217\n[1]\n'
  const pythonOut = "A {'n': 2} None\nb'21'\nRefused\n<urlopen error Denied>\n"
  const nested = `const run = await Promise.all([tools.sh.exec(${JSON.stringify(shell)}), tools.py.exec(${JSON.stringify(source)})])
text(JSON.stringify([await tools.market.echo('A'), ...run.map((r) => r.stdout)]))`
  const runs = [
    ['sh', shell, `0|${shellOut}|market.echo: Refused\ncurl: (7) Failed to fetch https://evil.example/: Denied\n`],
    ['py', source, `0|${pythonOut}|`],
    ['js', nested, JSON.stringify(['A', shellOut, pythonOut])],
  ] as const
  await using box = await Runtime.create({
    permissions: { net: ['api.example.org'] },
    tools: [
      javascript(),
      fs(),
      sh(),
      python(),
      network({
        transport: async (request) =>
          request.url.endsWith('/hop')
            ? new Response(null, { headers: { location: '/price' }, status: 307 })
            : new Response('21'),
      }),
      tool({
        actions: {
          echo: (input) => {
            if (input === 'no') throw new Errors.ActionError('Refused')
            return input ?? null
          },
        },
        name: 'market',
      }),
    ],
  })
  for (const [language, text, expected] of runs) {
    const line = await (async () => {
      if (language === 'js') {
        const [item] = (await box.js.exec(text)).output
        return item?.type === 'text' ? item.text : ''
      }
      const result = await box[language].exec(text)
      return `${result.exitCode}|${result.stdout}|${result.stderr}`
    })()
    assert.equal(line, expected, language)
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--shared', language, text], { encoding: 'utf8', input: '', timeout: 60000 })
      assert.equal(answer, expected, `${language} on ${path}`)
    }
  }
  process.stdout.write(`Differential (${count}): tools and requests from JavaScript, Python and the shell.\n`)
}

// A command listed in `hostCommands` leaves every SDK's shell as `sh.command`, though the
// runtime provides it, and its output feeds the runtime's own `wc`.
{
  const source = 'printf "a\\n" | grep a | wc -l'
  const expected = '["grep","a"] a\n|2\n'
  await using box = await Runtime.create({ tools: [sh()] })
  using cell = box.sh.spawn(source, { hostCommands: ['grep'] })
  const [call] = (await cell.next())!.pending
  assert.ok(call?.type === 'tool')
  const input = call.input as { argv: string[]; stdin: string }
  cell.resolve({ id: call.id, value: { status: 0, stdout: 'p\nq\n' } })
  assert.equal(await cell.next(), undefined)
  const result = cell.result
  assert.ok(result?.status === 'ok')
  const line = `${JSON.stringify(input.argv)} ${input.stdin}|${result.value?.stdout}`
  assert.equal(line, expected)
  for (const path of Object.values(natives)) {
    const answer = child.execFileSync(path, ['--host-commands', source], { encoding: 'utf8', input: '', timeout: 60000 })
    assert.equal(answer, expected, path)
  }
  process.stdout.write(`Differential (${count}): a listed shell command goes to the host.\n`)
}

// Every SDK inspects one script through the core's shell parser, with no command run. The
// expected lines are written by hand: `./ls` is a utility only in /bin, a function shadows `ls`,
// GNU grep rejects `--bogus`, the write grant ends at /work, the network grant names one host,
// `spawn` and `exec` both run `python3 -c` and tools in the runtime, and `eval` hides what it
// runs. The function body is dynamic too, since it may run after `eval`. The last line leaves
// `grep` and `python3` to the host, so both turn unknown and lose the option verdict.
{
  const source = [
    '(cd /bin && ./ls -a)',
    'ls() { echo mine; }; ls -a',
    'grep --bogus x a.txt',
    'echo hi > /etc/denied',
    'market.quote https://api.example.org/q https://evil.example/q',
    'deploy now',
    "python3 -c 'print(1)'",
    'eval "$cmd"',
  ].join('\n')
  const urls = '[https://api.example.org/q=true,https://evil.example/q=false]'
  const line = [
    'true false',
    '1 cd builtin - - [] []',
    '1 ./ls utility - true [] []',
    '2 echo dynamic eval - [] []',
    '2 ls function - - [] []',
    '3 grep utility - false [] []',
    '4 echo builtin - - [write:/etc/denied=false] []',
    `5 market.quote tool - - [] ${urls}`,
    '6 deploy unknown - - [] []',
    '7 python3 utility - - [] []',
    '8 eval builtin - - [] []',
    '8 - dynamic eval - [] []',
  ].join(';')
  const listed = line
    .replace('grep utility - false', 'grep unknown - -')
    .replace('python3 utility', 'python3 unknown')
  const expected = `${line}\n${line}\n${listed}`
  await using box = await Runtime.create({
    files: { '/work/a.txt': 'beta\n' },
    permissions: { net: ['api.example.org'] },
    tools: [
      fs(),
      sh(),
      python(),
      network({ transport: () => Promise.reject(new Error('Unreachable')) }),
      tool({ actions: { quote: () => null }, name: 'market' }),
    ],
  })
  const summary = (report: Awaited<ReturnType<typeof box.sh.inspect>>) =>
    [
      `${report.complete} ${report.runnable}`,
      ...report.commands.map((c) => {
        const paths = c.paths.map((p) => `${p.access}:${p.path}=${p.allowed}`).join(',')
        const urls = c.urls.map((u) => `${u.url}=${u.allowed}`).join(',')
        return `${c.line} ${c.name ?? '-'} ${c.kind} ${c.reason ?? '-'} ${c.options ?? '-'} [${paths}] [${urls}]`
      }),
    ].join(';')
  const spawned = summary(await box.sh.inspect(source))
  const executed = summary(await box.sh.inspect(source, { exec: true }))
  const left = summary(await box.sh.inspect(source, { hostCommands: ['grep', 'python3'] }))
  assert.equal(`${spawned}\n${executed}\n${left}`, expected)
  for (const path of Object.values(natives))
    assert.equal(
      child.execFileSync(path, ['--inspect', source], { encoding: 'utf8', input: '', timeout: 60000 }),
      expected,
      path,
    )
  process.stdout.write(`Differential (${count}): an inspected script's commands and verdicts.\n`)
}

// Every host binds a runtime's locale files into its snapshots, and every host refuses another
// host's snapshot under other, missing or extra files with the core's words for the first cause.
// A file whose body no longer matches its SHA-256, or whose header names another tag than its
// key, fails creation. The relabeled file keeps de's body, so only its header tag differs. A
// native host's built-in locales bind as the 59 files of src/intl/data supplied by hand, which
// the Wasm host takes as files, since its module embeds English alone.
{
  using dir = nodeFs.mkdtempDisposableSync(nodePath.join(nodeOs.tmpdir(), 'zembed-locales-'))
  const relabel = (bytes: Uint8Array, tag: string) => {
    const copy = bytes.slice()
    copy.fill(0, 24, 40)
    copy.set(new TextEncoder().encode(tag), 24)
    return copy
  }
  const german = relabel(new Uint8Array(nodeFs.readFileSync('src/intl/data/de.zint')), 'de-DE')
  const damaged = german.slice()
  damaged[damaged.length - 1]! ^= 1
  const edited = damaged.slice()
  edited.set(crypto.createHash('sha256').update(edited.subarray(96)).digest(), 40)
  const builtin = nodeFs.readdirSync('src/intl/data').filter((name) => !['locale.zint', 'collation.zint', 'zones.zint'].includes(name))
    .map((name) => name.slice(0, -'.zint'.length)).sort()
  assert.equal(builtin.length, 59)
  const files: Record<string, Uint8Array> = {
    damaged,
    edited,
    fr: new Uint8Array(nodeFs.readFileSync('src/intl/data/fr.zint')),
    german,
    ...Object.fromEntries(builtin.map((tag) => [`file-${tag}`, new Uint8Array(nodeFs.readFileSync(`src/intl/data/${tag}.zint`))])),
  }
  for (const [name, bytes] of Object.entries(files)) nodeFs.writeFileSync(nodePath.join(dir.path, `${name}.zint`), bytes)
  type Entries = readonly (readonly [string, string])[] | 'builtin'
  type Host = (entries: Entries, snapshot?: Uint8Array) => Promise<Uint8Array>
  const encode = (text: string) => new TextEncoder().encode(text)
  const wasmLocales: Host = async (entries, snapshot) => {
    if (entries === 'builtin') throw new Error('The Wasm host has no built-in locales.')
    const locales = Object.fromEntries(entries.map(([tag, name]) => [tag, files[name]!]))
    const box = await Runtime.create({ tools: [javascript({ locales })] }).catch(
      (error: Error & { code?: string }) => error,
    )
    if (box instanceof Error) {
      if (box.code === 'invalid-locale') return encode('invalid-locale')
      throw box
    }
    await using _ = box
    if (!snapshot) {
      using cell = box.js.spawn('text(await tools.a(1))')
      return new Uint8Array([...encode('ok\n'), ...cell.snapshot()])
    }
    try {
      box.js.restore({ snapshot }).close()
      return encode('ok')
    } catch (error) {
      const { code, message } = error as Error & { code?: string }
      if (code === 'stale-snapshot') return encode(`stale-snapshot:${message}`)
      throw error
    }
  }
  const nativeLocales = (file: string): Host => async (entries, snapshot) =>
    new Uint8Array(child.execFileSync(file, ['--locales'], {
      env: {
        ...process.env,
        ZEMBED_LOCALES: entries === 'builtin'
          ? entries
          : entries.map(([tag, name]) => `${tag}=${nodePath.join(dir.path, `${name}.zint`)}`).join(','),
      },
      input: snapshot ?? new Uint8Array(),
      maxBuffer: 9 << 20,
      timeout: 60000,
    }))
  const localeHosts: Record<string, Host> = { wasm: wasmLocales }
  for (const [name, file] of Object.entries(natives)) localeHosts[name] = nativeLocales(file)
  const restores = [
    { entries: [['de-DE', 'german']], line: 'ok' },
    { entries: [['de-DE', 'edited']], line: 'stale-snapshot:locale de-DE differs' },
    { entries: [], line: 'stale-snapshot:locale de-DE missing' },
    { entries: [['de-DE', 'german'], ['fr', 'fr']], line: 'stale-snapshot:locale fr extra' },
  ] as const
  const text = (bytes: Uint8Array) => new TextDecoder().decode(bytes)
  for (const [from, make] of Object.entries(localeHosts)) {
    const made = await make([['de-DE', 'german']])
    assert.equal(text(made.subarray(0, 3)), 'ok\n', from)
    for (const [to, restore] of Object.entries(localeHosts))
      for (const entry of restores)
        assert.equal(text(await restore(entry.entries, made.subarray(3))), entry.line, `${from} to ${to}`)
  }
  for (const [name, create] of Object.entries(localeHosts))
    for (const entries of [[['de-DE', 'damaged']], [['fr', 'german']]] as const)
      assert.equal(text(await create(entries)), 'invalid-locale', name)
  // The tags sort with `ar` first, so a runtime with fewer files misses it first, and a German
  // snapshot under the built-in set misses its relabeled tag.
  const byHand = builtin.map((tag) => [tag, `file-${tag}`] as const)
  const builtinRestores = [
    { entries: byHand, line: 'ok' },
    { entries: 'builtin', line: 'ok' },
    { entries: [], line: 'stale-snapshot:locale ar missing' },
    { entries: [['de', 'file-de']], line: 'stale-snapshot:locale ar missing' },
  ] as const
  let builtinCount = 0
  for (const [from, make] of Object.entries(localeHosts)) {
    const hand = await make(byHand)
    assert.equal(text(hand.subarray(0, 3)), 'ok\n', from)
    const german = await make([['de-DE', 'german']])
    for (const [to, restore] of Object.entries(localeHosts)) {
      if (to === 'wasm') continue
      assert.equal(text(await restore('builtin', hand.subarray(3))), 'ok', `${from} by hand to ${to} builtin`)
      assert.equal(text(await restore('builtin', german.subarray(3))), 'stale-snapshot:locale de-DE missing', `${from} to ${to}`)
    }
    if (from === 'wasm') continue
    const made = await make('builtin')
    assert.equal(text(made.subarray(0, 3)), 'ok\n', from)
    for (const [to, restore] of Object.entries(localeHosts))
      for (const entry of builtinRestores) {
        if (to === 'wasm' && entry.entries === 'builtin') continue
        assert.equal(text(await restore(entry.entries, made.subarray(3))), entry.line, `${from} builtin to ${to}`)
        builtinCount++
      }
  }
  process.stdout.write(`Differential (${count}): ${restores.length} locale restores across ${pairs}, 2 refused files, ` +
    `${builtinCount} restores of built-in locale snapshots.\n`)
}

// Each host builds the same image from the same setup, and every host runs every image.
// The Web image carries another library stamp: TypeScript loads the Web module for it, and
// the default native builds refuse it.
{
  const scripts = ['(() => { let total = 5; globalThis.ledger = { add: (n) => total += n } })()',
    'globalThis.rate = 2']
  const built = {
    ts: await Image.build({ scripts }),
  }
  for (const [name, path] of Object.entries(natives)) {
    const image = child.execFileSync(path, ['--image-build', ...scripts], {
      input: '', timeout: 60000,
    })
    assert.deepEqual(new Uint8Array(image), built.ts, name)
  }
  const damaged = built.ts.slice()
  damaged[damaged.length - 1]! ^= 1
  const web = await Image.build({ scripts, lib: ['web'] })
  const runs = [
    { image: built.ts, answer: '24', ts: '24' },
    { image: damaged, answer: 'invalid', ts: 'invalid' },
    { image: web, answer: 'invalid', ts: '24' },
  ]
  for (const entry of runs) {
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--image-run', 'text(ledger.add(7) * rate)'], {
        encoding: 'utf8',
        input: entry.image,
        timeout: 60000,
      })
      assert.equal(answer, entry.answer, path)
    }
    const answer = await Runtime.create({ tools: [javascript({ image: entry.image })] }).then(
      async (box) => {
        await using _ = box
        const run = await box.js.exec('text(ledger.add(7) * rate)')
        return run.output.map((item) => ('text' in item ? item.text : '')).join('')
      },
      () => 'invalid',
    )
    assert.equal(answer, entry.ts, 'ts')
  }
  for (const [script, name] of [['Date.now()', 'ClockDuringSetup'], ['for (;;) {}', 'SetupFuelExhausted']]) {
    const ts = await Image.build({ scripts: [script!] }).catch((error: Error) => error.message)
    for (const path of Object.values(natives)) {
      const answer = child.execFileSync(path, ['--image-build', script!], { encoding: 'utf8', input: '', timeout: 60000 })
      assert.equal(answer, ts, path)
    }
    assert.ok(String(ts).startsWith(`${name}: `), String(ts))
  }
  process.stdout.write(`Differential (${count}): one image from each host, 3 images on each host, 2 setup errors.\n`)
}

// Read the next hop from the private volume to keep the source size constant.
const hop = `const body = (await tools.fs.readText({path:'hop'})).text
  const child = await tools.js.exec(n === 15 ? "await tools.js.exec('text(42)')" :
    'const n=' + (n+1) + ';' + body)
  text(child.limit ? [n, child.limit] : child.output[0].text)`
// Child output belongs to its caller. Only the private volume crosses the realm boundary.
const nested = [
  {
    source: `import { js as run, fs as files } from 'zembed'
      await tools.fs.mkdir('quotes')
      await files.writeFile('quotes/price.txt', '21')
      const child = await tools.js.exec(
        'text(2 * Number(await tools.fs.readFile("quotes/price.txt", "utf8")))')
      text([tools.js === run, tools.fs === files, child.output[0].text,
        await tools.fs.glob('quotes/*.txt')])`,
    expected: '[true,true,"42",["quotes/price.txt"]]',
  },
  {
    // Granted tools stay under tools, so no tool name and no runtime global exist.
    source: `const child = await tools.js.exec(
        'text([typeof js, typeof globalThis.fs, typeof runtime])', {tools:['js']})
      text([typeof runtime, child.output[0].text])`,
    expected: '["undefined","[\\"undefined\\",\\"undefined\\",\\"undefined\\"]"]',
  },
  {
    source: `const body = ${JSON.stringify(hop)}
      await tools.fs.writeText({path:'hop', text:body})
      text((await tools.js.exec('const n=1;' + body)).output[0].text)`,
    expected: '[15,"operations"]',
  },
  {
    // Each loop spends roughly 40k. The second loan falls below that after the first.
    source: `const child = await tools.js.exec(\`
      const body = 'for(let i=0;i<20000;i++);'
      const first = await tools.js.exec(body)
      const second = await tools.js.exec(body)
      text([first.status, second.limit])
    \`, {limits:{fuel:100000}})
    text(child.output[0].text)`,
    expected: '["ok","fuel"]',
  },
  {
    source: `const children = await Promise.all([
      tools.js.exec('for(let i=0;i<10000;i++);text(1)'), tools.js.exec('text(2)')])
      text(children.map(child => child.output[0].text))`,
    expected: '["1","2"]',
  },
  {
    source: `globalThis.secret = 99
      const child = await tools.js.exec(\`
        await tools.fs.writeText({ path: 'child', text: '21' })
        text(typeof globalThis.secret)
      \`)
      const file = await tools.fs.readText({path:'child'})
      text([child.status, child.output[0].text, Number(file.text) * 2, file.startLine, file.lineCount])`,
    expected: '["ok","undefined",42,1,1]',
  },
  {
    source: `const child = await tools.js.exec(\`
      const blocked = await tools.js.exec(
        "text('before'); await tools.js.exec('');" +
        "text('after'); await tools.fs.readText({path:'denied'})")
      text([blocked.status, blocked.tool, blocked.output.map(item => item.text)])
    \`, { tools: ['js'] })
    text(child.output[0].text)`,
    expected: '["denied","fs.readText",["before","after"]]',
  },
  {
    // Every host refuses an exclusive write, honors a read range and keeps a leading BOM.
    source: `await tools.fs.writeFile('range', 'abcd')
      const refused = await tools.fs.writeFile('range', 'lost', { flag: 'wx' })
        .then(() => 'wrote', () => 'refused')
      const part = await tools.fs.readFile({ path: 'range', range: { offset: 1, length: 2 }, encoding: 'utf8' })
      await tools.fs.writeFile('bom', '\\uFEFFx')
      const bom = await tools.fs.readFile('bom', 'utf8')
      text([refused, part, await tools.fs.readFile('range', 'utf8'), bom.length])`,
    expected: '["refused","bc","abcd",2]',
  },
  {
    // Every host stores modes, owners, times and links, and refuses a link loop. lutimes sets
    // the link's own times. The guest's utimes reads seconds, and 0o100755 and 0o120777 are
    // 33261 and 41471.
    source: `await tools.fs.writeFile('meta', 'hi')
      await tools.fs.chmod('meta', 0o755)
      await tools.fs.chown('meta', 5, 6)
      await tools.fs.utimes('meta', 1, 2)
      await tools.fs.symlink('meta', 'meta-link')
      await tools.fs.link('meta', 'meta-hard')
      await tools.fs.symlink('loop-b', 'loop-a')
      await tools.fs.symlink('loop-a', 'loop-b')
      await tools.fs.lutimes('meta-link', 3, 4)
      const s = await tools.fs.stat('meta-link')
      const l = await tools.fs.lstat('meta-link')
      const loop = await tools.fs.readFile('loop-a').then(() => 'read', error => error.message)
      text([s.mode, s.nlink, s.uid, s.gid, s.atimeMs, s.mtimeMs, l.mode, l.type, l.mtimeMs,
        await tools.fs.readlink('meta-link'), loop])`,
    expected: '[33261,2,5,6,1000,2000,41471,"symlink",4000,"meta","ELOOP"]',
  },
  {
    // A failed child returns the exception text and the output before the throw.
    source: `const child = await tools.js.exec('text(1); throw new Error("boom")')
      text([child.status, child.error.message, child.output.length, Object.keys(child.stored).length])`,
    expected: '["failed","Error: boom",1,0]',
  },
  {
    source: `const short = await tools.js.exec('for (;;) {}', { limits: { fuel: 21000 } })
      const next = await tools.js.exec('text(42)')
      text([short.status, short.limit, next.output[0].text])`,
    expected: '["limited","fuel","42"]',
  },
  {
    // A fuel stop keeps the output written before it, even in the same step.
    source: `const child = await tools.js.exec("text('a'); await 0; text('b'); for (;;) {}",
        { limits: { fuel: 50000 } })
      text(JSON.stringify([child.limit, child.output.map(item => item.text)]))`,
    expected: '["fuel",["a","b"]]',
  },
  {
    // A first report past 16 MiB stops at the output limit, as one after a wait does.
    source: `const child = await tools.js.exec("text('x'.repeat(17 << 20))")
      text(JSON.stringify([child.status, child.limit, child.output.length]))`,
    expected: '["limited","outputBytes",0]',
  },
  {
    // A failed file request names its Node code, and a malformed one hides its reason.
    source: `const messages = []
      for (const f of [() => tools.fs.readFile('missing'),
        () => tools.fs.readFile({ path: 'missing', range: { offset: -1 } })])
        messages.push(await f().then(() => 'read', error => [error.message, error.code]))
      text(JSON.stringify(messages))`,
    expected: '[["ENOENT","ENOENT"],["Tool failed",null]]',
  },
  {
    // A live 2 MiB cell leaves less than the minimum heap for its own child.
    source: `const child = await tools.js.exec(\`
      const grandchild = await tools.js.exec('text(42)')
      text(grandchild.limit)
    \`, { limits: { memoryBytes: 2 << 20 } })
    text(child.output[0].text)`,
    expected: 'memoryBytes',
  },
  {
    // A child's value and log lines reach the parent as JSON, beside its output.
    source: `const child = await tools.js.exec("console.log('n', 1); text('t'); return [1, { a: 2 }]")
    text([child.value, child.logs, child.output[0].text])`,
    expected: '[[1,{"a":2}],[{"level":"log","text":"n 1"}],"t"]',
  },
  {
    // A child that ends with a call has no value, and its audio keeps the data URL.
    source: `const child = await tools.js.exec("audio('data:audio/wav;base64,AA'); text('x')")
    text([child.value === undefined, 'value' in child, child.output[0].type, child.output[0].dataUrl])`,
    expected: '[true,false,"audio","data:audio/wav;base64,AA"]',
  },
]
for (const entry of nested) {
  for (const path of Object.values(natives)) {
    const answer = child.execFileSync(path, ['--nested', entry.source], {
      encoding: 'utf8', input: '', timeout: 10000,
    })
    assert.equal(answer.trimEnd(), entry.expected, `${path}: ${entry.source}`)
  }
  assert.deepEqual(await os.js.exec(entry.source), {
    status: 'ok', output: [{ text: entry.expected, type: 'text' }], logs: [], stored: {},
  })
}
process.stdout.write(`Differential (${count}): ${nested.length} nested execution cases.\n`)

// Every SDK declares the same tools with the shared renderer. The input types come from
// Codex's renderer tests (rust-v0.174.0) and its sort and description rules, by hand.
const declared = `declare const tools: {
  market: {
    /**
     * Returns the price of \`units\` units.
     * Rounds to cents.
     */
    quote(input: {
      side?: "buy" | "sell";
      // How many
      units: number;
    }): Promise<unknown>;
    ping(input?: unknown): Promise<unknown>;
  };
  music: {
    /** Plays *\\/ now */
    track(input: (string) & ("A")): unknown;
  };
  /** Finds tool actions by words, a \`tools.<tool>.<action>\` path, or a tool's \`namespace\`. */
  search(query: string | {
    limit?: number;
    namespace?: string;
    offset?: number;
    query?: string;
  }): Promise<{
    items: { description: string; path: string; signature: string; }[];
    next: { offset: number; } | null;
    remaining: number;
  }>;
};
/** Finds tool actions by words, a \`tools.<tool>.<action>\` path, or a tool's \`namespace\`. */
declare function search(query: string | {
  limit?: number;
  namespace?: string;
  offset?: number;
  query?: string;
}): Promise<{
  items: { description: string; path: string; signature: string; }[];
  next: { offset: number; } | null;
  remaining: number;
}>;
/** Reaches only api.example.org over HTTPS. */
declare function fetch(input: string | URL | Request, init?: RequestInit): Promise<Response>;
`
// A Standard Schema that reports a fixed JSON Schema, as Zod, ArkType and Valibot report theirs.
const schema = (json: Record<string, unknown>) => ({
  '~standard': {
    jsonSchema: { input: () => json },
    validate: (value: unknown) => ({ value }),
    vendor: 'parity',
    version: 1 as const,
  },
})
await using declaring = await Runtime.createLite({
  permissions: { net: ['api.example.org'] },
  tools: [
    network({ transport: () => Promise.reject(new Error('Unreachable')) }),
    tool({
      actions: {
        quote: {
          description: 'Returns the price of `units` units.\nRounds to cents.',
          input: schema({
            properties: {
              side: { enum: ['buy', 'sell'] },
              units: { description: 'How many', type: 'integer' },
            },
            required: ['units'],
            type: 'object',
          }),
          run: () => null,
        },
        ping: () => null,
      },
      name: 'market',
    }),
    tool({
      actions: {
        track: {
          description: 'Plays */ now',
          input: schema({ $defs: { Label: { type: 'string' } }, $ref: '#/$defs/Label', enum: ['A'] }),
          run: () => null,
        },
      },
      name: 'music',
      sync: true,
    }),
    search(),
  ],
})
const hosts: Record<string, string> = { wasm: await declaring.declarations() }
for (const [name, path] of Object.entries(natives))
  hosts[name] = child.execFileSync(path, ['--declarations'], { encoding: 'utf8', input: '', timeout: 60000 })
for (const [host, text] of Object.entries(hosts)) assert.equal(text, declared, host)
process.stdout.write(`Differential (${count}): one declaration case.\n`)
