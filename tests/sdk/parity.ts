/**
 * Check automatic execution and exchange real snapshots across all nine SDK pairs.
 * Each worker checks a hand-computed transcript and rejects duplicate events on restore.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { Sandbox, type State } from '../../bindings/ts/dist/index.js'
import { javascript } from '../../bindings/ts/dist/programs/index.js'

await using os = await Sandbox.create({ programs: [javascript({ typescript: true })] })
const cases = [
  {
    source: `
      const box = await Promise.resolve({ n: 3 })
      let alias = box
      const bump = (() => { let step: number = 0; return () => box.n += ++step })()
      text(bump())`,
    next: `await 0; text([alias.n, bump(), alias === box, globalThis.box === undefined])`,
    slice: 0,
    start: 'done[]text:4|',
    resume: 'done[]text:[4,6,true,true]|',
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
    resume: 'waiting[1,2,]waiting[1,]done[]text:[42,"denied",3]|',
  },
  {
    source: `
      let total: number = 0
      for (let i = 1; i <= 5000; ++i) total += i
      text(total + await tools.offset(1))`,
    slice: 500,
    start: 'paused[]',
    resume: 'paused[]waiting[1,]offset:1:1|done[]text:12502542|',
  },
  {
    source: `
      const id = setTimeout(() => text('unexpected'), 123)
      clearTimeout(id)
      text(await tools.b(0).catch(() => 'caught'))`,
    slice: 0,
    start: 'waiting[2,]setTimeout:1:123|clear:1|b:2:0|',
    resume: 'waiting[2,]done[]text:caught|',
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
    const bytes = child.execFileSync(path, args, {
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
      case 'text': line += `text:${event.text}|`; break
      case 'store': line += `${event.key}=${JSON.stringify(event.value)}|`; break
      case 'yield': line += 'yield|'; break
      case 'image': assert.fail('Unexpected image.')
    }
  }
  return line
}

const wasm: Worker = (scenario, snapshot) => {
  if ('next' in scenario) {
    const session = snapshot ? os.js.session.restore({ snapshot }) : os.js.session.create()
    try {
      const turn = session.spawn(snapshot ? { source: scenario.next } : {
        language: 'ts', source: scenario.source,
      })
      return { bytes: snapshot ? new Uint8Array() : session.snapshot(), line: describe(turn.state) }
    } finally {
      session.close()
    }
  }
  const cell = snapshot ? os.js.restore({ snapshot }) : os.js.spawn({
    language: 'ts', limits: { slice: scenario.slice }, source: scenario.source,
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
        else cell.resolve({ id: call.id, value: 42 })
      } else return { bytes: new Uint8Array(), line }
      if (cell.state.status !== 'paused') line += describe(cell.state)
    }
    assert.fail('Too many steps.')
  } finally {
    cell.close()
  }
}

const rust = 'target/debug/examples/parity'
const zig = 'zig-out/bin/sdk-parity'
const workers = {
  rust: native(rust),
  wasm,
  zig: native(zig),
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
process.stdout.write(`Differential (3): ${cases.length} scenarios across all nine SDK pairs.\n`)

// A refused turn must leave the session available to run the same source with js.
const source = 'text(42)'
const session = os.js.session.create()
try {
  await assert.rejects(session.exec({ programs: [], source }), { code: 'denied' })
  assert.deepEqual(await session.exec({ programs: ['js'], source }), {
    output: [{ type: 'text', text: '42' }], status: 'done', stored: {},
  })
} finally {
  session.close()
}

// One write plus n - 1 reads leaves either zero or one slot for the last batch.
for (const n of [256, 255]) {
  const script = `
    await sandbox.fs.writeText({path:'seed${n}', text:'ok'})
    for (let i = 1; i < ${n}; i++) await sandbox.fs.readText({path:'seed${n}'})
    text('before')
    const calls = Array.from({length:${257 - n}}, () =>
      sandbox.fs.writeText({path:'partial', text:'bad'}))
    text('after')
    await Promise.all(calls)`
  for (const path of [rust, zig])
    child.execFileSync(path, ['--admission', source, script], { input: '', timeout: 10000 })
  await using box = await Sandbox.create()
  assert.deepEqual(await box.js.exec({ source: script }), {
    limit: 'operations', output: [{ type: 'text', text: 'before' }], status: 'limited',
  })
  assert.equal((await box.fs.writeText({ path: 'partial', text: 'ok' })).status, 'committed')
}
process.stdout.write('Differential (3): session grants and two action budget boundaries.\n')
