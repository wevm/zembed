/**
 * Exchange real snapshots across all nine SDK pairs. Every worker checks the same
 * hand-computed transcript, including the absence of duplicate events on restore.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { Os, type State } from '../../bindings/ts/dist/index.js'
import { javascript } from '../../bindings/ts/dist/programs/index.js'

// Retain two lines from yes, then echo one argument per line before the binary report.
for (const [exe, ...args] of [
  ['zig-out/bin/example-jobs'],
  ['target/debug/examples/jobs'],
  [process.execPath, '--import', './bindings/ts/scripts/resolve.ts', 'bindings/ts/examples/jobs.ts'],
]) {
  assert.ok(exe)
  const output = child.execFileSync(exe, args, { encoding: 'utf8', timeout: 10_000 })
  assert.equal(output, 'y\ny\na\nb\n3 bytes, stderr: note, exit: 7\n', exe)
}
process.stdout.write('Differential (3): direct commands, child grants and timers.\n')

await using os = await Os.create({ programs: [javascript({ typescript: true })] })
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

const workers = {
  rust: native('target/debug/examples/parity'),
  wasm,
  zig: native('zig-out/bin/sdk-parity'),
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

// A review survives a later write without transferring a capability between hosts.
await os.fs.writeText({ path: 'note', text: 'A' })
await using branch = await os.fork()
await branch.fs.writeFile({ path: 'note', mode: 'replace', data: 'X' })
const changes = await branch.diff()
await branch.fs.writeFile({ path: 'note', mode: 'replace', data: 'Y' })
assert.deepEqual(await os.apply({ changes }), { status: 'committed' })
const published = (await os.fs.readText({ path: 'note' })).text
assert.equal(published, 'X')
for (const path of ['zig-out/bin/sdk-parity', 'target/debug/examples/fork']) {
  const output = child.execFileSync(path, ['fork'], { encoding: 'utf8', timeout: 10000 })
  assert.equal(output, `${published}\n`, path)
}
process.stdout.write('Differential (3): frozen fork publication.\n')
