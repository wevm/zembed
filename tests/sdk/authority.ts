/** Compare private files, isolated runs and restored Node cells on three public SDKs. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import { Os } from '../../bindings/ts/dist/index.js'
import { javascript, python, sh } from '../../bindings/ts/dist/programs/index.js'

// Use real, harmless host inputs. A missing file or environment variable proves nothing.
process.env.ZEMBED_SAMPLE = 'green'
process.env.ZEMBED_OTHER = 'red'
const file = fs.realpathSync('README.md')
const tool = 'text(2 * await tools.price())'
const loop = 'for(let i=0;i<100000;i++){}'
const ambient = `text([process.env.ZEMBED_SAMPLE,
  require('node:fs').existsSync(${JSON.stringify(file)}), typeof fetch])`
const network = `await fetch('https://authority.invalid/')`
// Use a separate cell because values already copied into the guest survive a snapshot.
const initial = `await tools.stop(process.env.ZEMBED_SAMPLE === 'green' &&
  process.env.ZEMBED_OTHER === undefined ? 7 : 8)`
const checkpoint = `await tools.stop(7); text([process.env.ZEMBED_SAMPLE,process.env.ZEMBED_OTHER])`

// Neither denied append nor a sibling read can change A. Only the writer contributes B.
const expected = `read=A
write=denied
empty=denied
widen=denied
sibling=denied
append=AB
shell-write=denied
shell-sibling=denied
utility=denied
shell-fuel=limited
pipeline=ABC
py=ABC
py-files=denied
py-limits=bounded
combined=ABCD
py-drop=denied
m2=/work/a/log:1-3
m2-cross=denied
tool=42
drop=permission-denied
regain=denied
fuel=limited
ambient=[null,false,"function"]
network=permission-denied
`
const resumed = '[null,null]\n["green",null]\n'
const denied = { name: 'Os.HostError', code: 'denied' }
const refused = { output: [], reason: 'permission-denied', status: 'failed' }

async function pipeline(os: Os.View<'fs' | 'js' | 'sh'>) {
  const read = ['/work/a']
  const reader = os.scope({ permissions: { read } })
  await assert.rejects(reader.sh.exec({ source: 'printf X | cat >> /work/a/log' }), denied)
  await assert.rejects(reader.sh.exec({ source: 'cat /work/a2/log' }), denied)
  const limited = os.scope({ programs: ['fs', 'sh', 'printf'] })
  const source = 'printf X >> /work/a/log; cat /work/a/log'
  await assert.rejects(limited.sh.exec({ source }), denied)
  assert.throws(() => limited.scope({ programs: ['sh', 'cat'] }), denied)
  const tiny = os.scope({ limits: { fuel: 1 } }).scope({})
  const limit = { name: 'Os.HostError', code: 'limit' }
  await assert.rejects(tiny.sh.exec({ source: 'printf X' }), limit)
  assert.throws(() => tiny.scope({ limits: { fuel: 2 } }), limit)

  const writer = os.scope({
    permissions: { read, write: ['/work/a/log'] },
    programs: ['fs', 'sh', 'printf', 'cat'],
  })
  const result = await writer.sh.exec({ source: 'printf C | cat >> /work/a/log; cat /work/a/log' })
  assert.equal(result.exitCode, 0)
  assert.deepEqual(result.stderr, new Uint8Array())
  return new TextDecoder().decode(result.stdout)
}

async function programs(os: Os.View<'fs' | 'js' | 'py' | 'sh'>) {
  const read = ['/work/a']
  const path = '/work/a/log'
  const sibling = '/work/a2/log'
  const limits = { fuel: 100_000, memoryBytes: 32 << 20 }
  const limit = { name: 'Os.HostError', code: 'limit' }
  const reader = os.scope({ programs: ['fs', 'py'], permissions: { read }, limits }).scope({})
  const source = "print(open('/work/a/log').read())"
  await assert.rejects(reader.py.exec({ source, fuel: limits.fuel + 1 }), limit)
  assert.throws(() => reader.scope({ limits: { memoryBytes: limits.memoryBytes + 1 } }), limit)
  await assert.rejects(reader.sh.exec({ source: 'cat /work/a/log' }), denied)
  await assert.rejects(reader.js.exec({ source: 'text(1)' }), denied)
  const isolated = reader.scope({ programs: ['py'] })
  assert.throws(() => isolated.scope({ programs: ['fs'] }), denied)
  const blocked = { code: 1, stdout: '', stderr: 'PermissionError\n' }
  assert.deepEqual(await isolated.py.exec({ source }), blocked)
  assert.deepEqual(await reader.py.exec({ source: "print(open('/work/a2/log').read())" }), blocked)
  assert.deepEqual(await reader.py.exec({
    source: "with open('/work/a/log', 'a') as f:\n    f.write('X')",
  }), blocked)
  const result = await reader.py.exec({ source, fuel: limits.fuel })
  assert.deepEqual(result, { code: 0, stdout: 'ABC\n', stderr: '' })

  const writer = os.scope({
    cwd: '/work/a', permissions: { read, write: [path] },
    programs: ['fs', 'py', 'sh', 'cat'], tools: [],
  })
  const append = { source: "with open('log', 'a') as f:\n    f.write('D')" }
  assert.deepEqual(await writer.py.exec(append), { code: 0, stdout: '', stderr: '' })
  const cat = await writer.sh.exec({ source: 'cat log' })
  assert.equal(cat.exitCode, 0)
  assert.deepEqual(cat.stderr, new Uint8Array())
  const files = writer.scope({ programs: ['fs'] })
  await assert.rejects(files.py.exec(append), denied)
  assert.throws(() => files.scope({ programs: ['py'] }), denied)

  const hits = await writer.fs.grep({ path: '/work/a', text: 'BC' })
  assert.deepEqual(hits, { matches: [{ path, line: 1, startByte: 1, endByte: 3 }], truncated: false })
  await assert.rejects(writer.fs.grep({ path: '/work', text: 'BC' }), denied)
  await assert.rejects(writer.fs.open({ path: sibling }), denied)
  await assert.rejects(writer.fs.rename({ path: 'log', to: sibling }), denied)
  await assert.rejects(writer.scope({ permissions: { read } }).fs.rm({ path: 'log' }), denied)
  assert.equal((await os.fs.readText({ path })).text, 'ABCD')
  assert.equal((await os.fs.readText({ path: sibling })).text, 'other')
  return `py=${result.stdout}py-files=denied\npy-limits=bounded\n` +
    `combined=${new TextDecoder().decode(cat.stdout)}\npy-drop=denied\n` +
    `m2=${path}:1-3\nm2-cross=denied\n`
}

async function scopes() {
  let calls = 0
  await using os = await Os.create({
    files: { '/work/a/log': 'A', '/work/a2/log': 'other' },
    programs: [javascript({ lib: ['node'], tools: { price: () => ++calls * 21 } }), sh(), python()],
  })
  const path = '/work/a/log'
  const sibling = '/work/a2/log'
  const reader = os.scope({ permissions: { read: ['/work/a'] } })
  const write = { permissions: { write: ['/work/a'] } }
  const first = await reader.scope({}).fs.readText({ path })
  await assert.rejects(reader.fs.appendFile({ path, data: 'B' }), denied)
  await assert.rejects(reader.scope({ permissions: {} }).fs.readText({ path }), denied)
  assert.throws(() => reader.scope(write), denied)
  assert.equal((await os.fs.readText({ path: sibling })).text, 'other')
  await assert.rejects(reader.fs.readText({ path: sibling }), denied)
  assert.equal((await os.scope(write).fs.appendFile({ path, data: 'B' })).status, 'committed')
  const last = await os.fs.readText({ path })
  const output = await pipeline(os)
  const combined = await programs(os)

  await using branch = await os.fork()
  assert.throws(() => branch.scope({ tools: ['price'] }), denied)
  for (const program of ['js', 'sh', 'py'])
    assert.throws(() => branch.scope({ programs: [program] }), denied)

  const view = os.scope({ tools: ['price'] })
  const result = await view.js.exec({ source: tool })
  assert.deepEqual(result, { code: 0, output: [{ type: 'text', text: '42' }], status: 'exited' })
  const bare = view.scope({ tools: [] })
  assert.deepEqual(await bare.js.exec({ source: tool }), refused)
  assert.equal(calls, 1)
  assert.throws(() => bare.scope({ tools: ['price'] }), denied)
  const capped = os.scope({ limits: { fuel: 21_000 } })
  assert.deepEqual(await capped.scope({}).js.exec({ source: loop }), {
    limit: 'fuel', output: [], status: 'limited',
  })

  await using fresh = await Os.create({ programs: [javascript({ lib: ['node'] })] })
  assert.deepEqual(fresh.capabilities.hostTools, [])
  const probe = await fresh.js.exec({ source: ambient })
  assert.equal(probe.status, 'exited')
  assert.equal(probe.code, 0)
  assert.equal(probe.output.length, 1)
  const text = probe.output[0]
  assert.ok(text?.type === 'text')
  assert.deepEqual(await fresh.js.exec({ source: network }), refused)
  return `read=${first.text}\nwrite=denied\nempty=denied\nwiden=denied\nsibling=denied\n` +
    `append=${last.text}\nshell-write=denied\nshell-sibling=denied\nutility=denied\n` +
    `shell-fuel=limited\npipeline=${output}\n${combined}tool=42\ndrop=permission-denied\n` +
    `regain=denied\nfuel=limited\n` +
    `ambient=${text.text}\nnetwork=permission-denied\n`
}

const stop = { type: 'tool', id: 1, name: 'stop', input: 7 }
const narrow = { env: ['ZEMBED_SAMPLE'] }
async function wasm(source: string, snapshot?: Uint8Array) {
  await using os = await Os.create({
    programs: [javascript({ lib: ['node'], sandbox: { env: ['ZEMBED_SAMPLE', 'ZEMBED_OTHER'] } })],
  })
  if (!snapshot) {
    const cell = os.js.spawn({ source, sandbox: narrow })
    try {
      assert.equal(cell.state.status, 'waiting')
      assert.deepEqual(cell.state.events, [stop])
      assert.deepEqual(cell.state.pending, [stop])
      return cell.snapshot()
    } finally {
      cell.close()
    }
  }
  let lines = ''
  for (const options of [{ snapshot }, { snapshot, sandbox: narrow }]) {
    const cell = os.js.restore(options)
    try {
      assert.equal(cell.state.status, 'waiting')
      assert.deepEqual(cell.state.events, [])
      assert.deepEqual(cell.state.pending, [stop])
      const state = cell.resolve({ id: 1, value: null })
      assert.equal(state.status, 'done')
      assert.deepEqual(state.pending, [])
      assert.equal(state.events.length, 1)
      const event = state.events[0]
      assert.ok(event?.type === 'text')
      lines += `${event.text}\n`
    } finally {
      cell.close()
    }
  }
  return Buffer.from(lines)
}

function native(path: string) {
  return (args: readonly string[], input: Uint8Array = new Uint8Array()) =>
    child.execFileSync(path, args, { input, maxBuffer: 8 << 20, timeout: 10_000 })
}

const rust = native('target/debug/examples/authority')
const zig = native('zig-out/node/bin/sdk-authority')
const node = native(process.execPath)
const jobs = node(['tests/sdk/authority_jobs.ts'])
const forks = node(['tests/sdk/authority_forks.ts'])
assert.equal(jobs.toString().split('\n').length, 4)
assert.equal(forks.toString().split('\n').length, 5)
for (const host of [rust, zig]) assert.deepEqual(host([]), Buffer.concat([jobs, forks]))

const args = [tool, loop, ambient, network]
for (const [name, result] of Object.entries({
  rust: rust(args).toString(), wasm: await scopes(), zig: zig(args).toString(),
})) assert.equal(result, expected, name)

const hosts = {
  rust: (source: string, input?: Uint8Array) => rust([source], input),
  wasm,
  zig: (source: string, input?: Uint8Array) => zig([source], input),
}
for (const [from, start] of Object.entries(hosts)) {
  assert.ok((await start(initial)).length > 0)
  const snapshot = await start(checkpoint)
  assert.ok(snapshot.length > 0)
  for (const [to, restore] of Object.entries(hosts)) {
    const result = await restore(checkpoint, Uint8Array.from(snapshot))
    assert.equal(Buffer.from(result).toString(), resumed, `${from} to ${to}`)
  }
}
const rows = (expected + jobs + forks).trimEnd().split('\n').length
process.stdout.write(`Differential (3): ${rows} rows per SDK, 9 snapshot pairs, 2 grants per pair.\n`)
