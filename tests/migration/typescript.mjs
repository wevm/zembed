/** @module Run typed cells on both public hosts, then exchange their snapshots. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

const [, , binary, plain, typed] = process.argv
const host = new wasi.WASI({ version: 'preview1' })
const module = new WebAssembly.Module(fs.readFileSync(typed))
const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal } })
host.initialize(instance)
const vm = instance.exports
assert.ok(!WebAssembly.Module.exports(new WebAssembly.Module(fs.readFileSync(plain)))
  .some(entry => entry.name === 'zcc_start_ts'))

function native(...requests) {
  const input = requests.map(r => JSON.stringify({ id: 'cell', ...r }) + '\n').join('')
  return child.execFileSync(binary, { input, timeout: 10000, encoding: 'utf8' })
    .trim().split('\n').map(line => JSON.parse(line))
}

function put(bytes) {
  const p = vm.zcc_allocate(bytes.length)
  assert.ok(p)
  new Uint8Array(vm.memory.buffer, p, bytes.length).set(bytes)
  return [p, bytes.length]
}

function report(c) {
  const p = vm.zcc_report(c) >>> 0
  return JSON.parse(Buffer.from(vm.memory.buffer, p, vm.zcc_report_len(c)).toString())
}

const context = put(Buffer.from('{"stored":[],"room":1048576}'))
const limits = [4 << 20, 1000000n]
function wasm(request) {
  const c = vm.zcc_open(...limits)
  assert.ok(c)
  const start = request.language === 'ts' ? vm.zcc_start_ts : vm.zcc_start
  const src = put(Buffer.from(request.source))
  let status = start(c, ...context, ...src)
  for (const reply of request.answers ?? []) {
    const bytes = put(Buffer.from(JSON.stringify(reply.value)))
    status = vm.zcc_resolve(c, reply.call, ...bytes, 0)
    vm.zcc_free(...bytes)
  }
  const result = { status, report: report(c) }
  if (request.snapshot) {
    const packed = vm.zcc_snapshot(c)
    assert.ok(packed)
    const p = Number(packed & 0xffffffffn)
    const size = Number(packed >> 32n)
    result.snapshot = Buffer.from(vm.memory.buffer, p, size).toString('base64')
    vm.zcc_free(p, size)
  }
  vm.zcc_free(...src)
  vm.zcc_close(c)
  return result
}

const done = text => ({ status: 1, report: { calls: [], output: [{ type: 'text', text }] } })
const cases = [
  [`import type { Row as Item } from 'absent'; export type { Item };
    interface R<T> { readonly n: T; name?: string }
    type Rows = Array<R<number> & { tag: 'a' | 'b' }>;
    const rows: Rows=[{ n: 42, tag: 'a' }] as const satisfies Rows;
    const [r]: [R<number>] = rows; text(r!.n)`, '42'],
  [`const id = <T extends object>(x:T):T => x;
    const f = async <U,>(x?: U): Promise<U> => x;
    text(await f<number>(id<{n:number}>({n:42}).n))`, '42'],
  [`function first<T,U>(x:T,y:U):T{return x}
    const pick = (x:number=first<number,string>(42,'b'))=>x; text(pick())`, '42'],
  [`const x: number = 'unchecked'; text(x)`, 'unchecked'],
  [`function id(this: object, x: number): number { return x }
    text(id.length + id(41))`, '42'],
  [`const f = function(){} as unknown; text(f.name)`, 'f'],
  [`const x=1; text(x as number < 2)`, 'true'],
  [`const t=true,y=10; const a=t?(y):z=>z; const b=t?(n):number=>n*2:null;
    text(a + b!(16))`, '42'],
  [`const o={n:42,m<T>(v:T){return this.n}};text(o.m!<string>('v'))`, '42'],
  [`const type=1; text(type < 3 && 5 > 4 ? 42 : 0)`, '42'],
  [`const v: Array<Array<number>>=[[42]]; text(v[0][0] >> 1)`, '21'],
  [`type A = ${'A<'.repeat(255)}number${'>'.repeat(255)};text(42)`, '42'],
  [`const n=1; text(${'n<'.repeat(180)}n${'>'.repeat(180)})`, '1'],
  [`const n=1; text(${'n<'.repeat(180)}n);`, 'true'],
  [`const n=1; text(${'n<'.repeat(180)}n > 0)`, 'true'],
  [`const n=1, f=42; text(${'n<'.repeat(180)}f<T>)`, 'true'],
  [`const n=1, f=<T>(x:T)=>x; const x=n<n<n; text(f<Array<number>>(41)+x)`, '42'],
  [`const f=<T>(x:T)=>x; text(f<')'>(20)+f<{a:N;b:N}>(22))`, '42'],
  [`const f=<T>(x:T)=>x; text(1 < f</* ) */ number>(42))`, 'true'],
  [`let n=0; const k=Symbol(); class C { declare [++n]; [k]:number=42;
    #id<T>(x:T){return x} get(){return this.#id<number>(this[k])} } text(new C().get()+n)`, '42'],
]
for (const [source, expected] of cases) {
  const request = { source, language: 'ts' }
  assert.deepEqual(native(request), [done(expected)], source)
  assert.deepEqual(wasm(request), done(expected), source)
}

for (const source of [
  'enum E { A }', 'namespace X {}', 'class C { constructor(public x: number) {} }',
  'const node = <p/>', 'type Bad = {x:};', 'const x: = 1', 'type T = [number,,string]',
  'class C extends Array<number {}',
  `type T = ${'T<'.repeat(256)}number${'>'.repeat(256)}`]) {
  const request = { language: 'ts', source: `tools.bad()\n${source}` }
  const [result] = native(request)
  assert.equal(result.status, 2, source)
  assert.deepEqual(result.report.calls, [])
  assert.match(result.report.error, /SyntaxError:.*\n +at <cell>:2:/)
  assert.deepEqual(wasm(request), result)
}

for (const run of [request => native(request)[0], wasm]) {
  const nested = `text(${'n<'.repeat(180)}n /* no closer */)`
  assert.match(run({ language: 'ts', source: nested }).report.error, /type syntax too complex/)
  const source = 'const x: number = 1; throw Error(42)'
  assert.match(run({ language: 'ts', source }).report.error, /<cell>:1:27\)/)
}

// The native host caches a module on its second run. Switching modes must miss it.
const js = { source: `const f = x=>x, T=1; text(f<T>(42))` }
const ts = { ...js, language: 'ts' }
assert.deepEqual(native(js, js, ts, ts, js), [
  done('false'), done('false'), done('42'), done('42'), done('false'),
])
assert.deepEqual(wasm(js), done('false'))
assert.deepEqual(wasm(ts), done('42'))
assert.equal(native({ ...js, language: 'tsx' })[0].status, 2)
for (const request of [{ source: 'const n:number=1' },
  { source: `import type from 'absent'`, language: 'ts' },
  { source: `Function('const n:number=1')()`, language: 'ts' }]) {
  assert.equal(native(request)[0].status, 2)
  assert.equal(wasm(request).status, 2)
}

const waiting = {
  language: 'ts',
  source: 'const n: number = await tools.echo(21); text(n * 2)',
  snapshot: true,
}
const calls = [{ id: 1, input: '21', tool: 'echo' }]
const [fromNative] = native(waiting)
const fromWasm = wasm(waiting)
for (const result of [fromNative, fromWasm]) {
  assert.equal(result.status, 0)
  assert.deepEqual(result.report.calls, calls)
}
const [thawed, resolved] = native(
  { thaw: fromWasm.snapshot }, { call: 1, value: 21, failed: false },
)
assert.deepEqual(thawed.report.calls, calls)
assert.deepEqual(resolved, done('42'))
const snapshot = put(Buffer.from(fromNative.snapshot, 'base64'))
const cell = vm.zcc_thaw(...limits, ...snapshot)
assert.ok(cell)
assert.deepEqual(report(cell).calls, calls)
assert.equal(vm.zcc_resolve(cell, 1, ...put(Buffer.from('21')), 0), 1)
assert.deepEqual(report(cell), done('42').report)
vm.zcc_close(cell)

// A runtime image's frozen cells resolve in place at the heap's 16 bytes. The typed module
// refuses the image 8 bytes past an alignment and accepts it at one.
const setup = Buffer.from('globalThis.answer = 42')
const scripts = Buffer.alloc(4 + setup.length)
scripts.writeUInt32LE(setup.length, 0)
setup.copy(scripts, 4)
const built = vm.zcc_image_build(64 << 20, ...put(scripts))
const imageSize = Number(built >> 32n)
const imageBytes = Buffer.from(new Uint8Array(vm.memory.buffer, Number(built & 0xffffffffn), imageSize))
const shifted = vm.zcc_allocate(imageSize + 8)
new Uint8Array(vm.memory.buffer, shifted + 8, imageSize).set(imageBytes)
assert.equal(vm.zcc_image(shifted + 8, imageSize), -1)
assert.equal(vm.zcc_image(Number(built & 0xffffffffn), imageSize), 0)
vm.zcc_free(shifted, imageSize + 8)
assert.deepEqual(wasm({ source: 'text(answer)' }), done('42'))

if (process.argv[5]) {
  const { upstream } = await import('./upstream.mjs')
  upstream(process.argv[5], request => {
    const replies = []
    const output = []
    for (let i = 0; i < 32; i++) {
      const result = native(request, ...replies).at(-1)
      assert.deepEqual(wasm({ ...request, answers: replies }), result, request.source)
      output.push(...result.report.output)
      if (result.status !== 0) return { ...result, report: { ...result.report, output } }
      const [call] = result.report.calls
      assert.equal(call.tool, 'echo')
      replies.push({ call: call.id, value: JSON.parse(call.input), failed: false })
    }
    assert.fail('too many tool calls')
  })
}
