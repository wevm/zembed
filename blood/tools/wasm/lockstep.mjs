/**
 * @module Compare two builds of zembed-cell.wasm call by call.
 *
 * node --no-warnings blood/tools/wasm/lockstep.mjs EXPECTED ACTUAL [--checks N] [CASE.js ...]
 *
 * Both modules run each case of tests/js. Every status, report and waiting list must be equal, and
 * a snapshot may differ only in its clock, seed and checksum bytes. Each module then thaws the other
 * one's snapshot and answers the same call. A second pass covers what no case reaches: trees,
 * slices, sessions, journals, deterministic cells and refused arguments.
 */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

const memory = 64 << 20
const empty = '{"stored":[],"room":1048576}'
let top = new URL('.', import.meta.url)
while (!fs.existsSync(new URL('include/zembed.h', top))) top = new URL('..', top)
const root = new URL('tests/js/', top)
/** The clocks, the seed and the checksum of a snapshot take at most this many bytes. */
const maskedBytes = 40

const args = process.argv.slice(2)
const at = args.indexOf('--checks')
const checks = at < 0 ? 2000n : BigInt(args.splice(at, 2)[1])
const [expected, actual, ...only] = args
assert.ok(actual, 'usage: lockstep.mjs EXPECTED ACTUAL [--checks N] [CASE.js ...]')

/** One module instance behind calls that take and return JavaScript values. */
function load(path) {
  const module = new WebAssembly.Module(fs.readFileSync(path))
  const names = WebAssembly.Module.exports(module).map((item) => item.name)
  const calls = []

  function boot() {
    const host = new wasi.WASI({ version: 'preview1' })
    // A fixed clock and seed for the cells that a journal serves.
    const journal = (cell, kind) => {
      calls.push(kind)
      return kind === 2 ? 0.25 : 1700000000000 + calls.length
    }
    const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal } })
    host.initialize(instance)
    return instance.exports
  }

  const self = { calls, names, vm: boot() }
  self.boot = () => { self.vm = boot() }
  self.bytes = (pointer, length) => Buffer.from(self.vm.memory.buffer, pointer >>> 0, length)
  self.put = (data) => {
    const bytes = Buffer.from(data)
    const pointer = self.vm.zcc_allocate(bytes.length) >>> 0
    assert.equal(pointer % 16, 0)
    self.bytes(pointer, bytes.length).set(bytes)
    return [pointer, bytes.length]
  }
  /** Calls `name` with each string or buffer copied in for the call. */
  self.call = (name, ...values) => {
    const held = []
    const flat = values.flatMap((value) => {
      if (typeof value !== 'string' && !Buffer.isBuffer(value)) return [value]
      held.push(self.put(value))
      return held.at(-1)
    })
    const result = self.vm[name](...flat)
    for (const buffer of held) self.vm.zcc_free(...buffer)
    return result
  }
  self.report = (cell) => self.bytes(self.vm.zcc_report(cell), self.vm.zcc_report_len(cell)).toString()
  self.snapshot = (cell) => {
    const packed = BigInt.asUintN(64, self.vm.zcc_snapshot(cell))
    if (packed === 0n) return null
    const pointer = Number(packed & 0xffffffffn)
    const length = Number(packed >> 32n)
    const copy = Buffer.from(self.bytes(pointer, length))
    self.vm.zcc_free(pointer, length)
    return copy
  }
  return self
}

const sides = [load(expected), load(actual)]
const count = { cases: 0, replies: 0, snapshots: 0, thaws: 0, calls: 0, failures: 0 }

function fail(name, what, values) {
  count.failures++
  console.log(`${name}: ${what}`)
  for (const value of values) console.log(`  ${String(value).slice(0, 300)}`)
}

/** Runs `step` on both modules. A trap is a value too, and its instance starts again. */
function both(step) {
  return sides.map((side, i) => {
    try {
      return step(side, i)
    } catch (error) {
      if (!(error instanceof WebAssembly.RuntimeError)) throw error
      side.boot()
      return { trap: true }
    }
  })
}

function same(name, what, values) {
  const text = values.map((value) => JSON.stringify(value, (_, v) => (typeof v === 'bigint' ? `${v}n` : v)))
  if (text[0] === text[1]) return true
  fail(name, what, text)
  return false
}

/** The next answer a host gives to `call`: the input, or a failure for the `fail` tool. */
const answer = (call) => [JSON.stringify(JSON.parse(call.input)), call.tool === 'fail' ? 1 : 0]

function runCase(name, source) {
  count.cases++
  const cells = both((side) => side.vm.zcc_open(memory, checks))
  let state = both((side, i) => side.call('zcc_start', cells[i], empty, source))
  const queue = []
  for (let round = 0; round < 64; round++) {
    const replies = both((side, i) => (state[i].trap ? state[i] : { status: state[i], report: side.report(cells[i]) }))
    count.replies++
    if (!same(name, `reply ${round}`, replies)) return
    if (state[0] !== 0) break
    if (!same(name, `waiting ${round}`, both((side, i) => [side.vm.zcc_waiting(cells[i]), side.report(cells[i])]))) return

    queue.push(...JSON.parse(replies[0].report).calls)
    if (queue.length === 0) break
    const next = queue.shift()
    const images = both((side, i) => side.snapshot(cells[i]))
    if (!same(name, `snapshot ${round}`, images.map((image) => image && image.length))) return
    if (images[0]) {
      count.snapshots++
      const differ = images[0].reduce((n, byte, i) => n + (byte !== images[1][i] ? 1 : 0), 0)
      if (differ > maskedBytes) fail(name, `snapshot ${round} differs in ${differ} bytes`, [])
      const thawed = both((side, i) => {
        const cell = side.call('zcc_thaw', memory, checks, images[1 - i])
        if (cell <= 1) return [cell]
        const before = side.report(cell)
        const status = side.call('zcc_resolve', cell, next.id, ...answer(next))
        const result = [before, status, side.report(cell)]
        side.vm.zcc_close(cell)
        return result
      })
      count.thaws++
      same(name, `thaw ${round}`, thawed)
    }
    state = both((side, i) => side.call('zcc_resolve', cells[i], next.id, ...answer(next)))
  }
  both((side, i) => side.vm.zcc_close(cells[i]))
}

for (const file of fs.readdirSync(root).filter((name) => name.endsWith('.js')).sort()) {
  // The web globals need the image of another library.
  if (file === 'web.js' || (only.length > 0 && !only.includes(file))) continue
  const [head, ...cases] = fs.readFileSync(new URL(file, root), 'utf8').split(/^\/\/@ /m)
  for (const text of cases) {
    const end = text.indexOf('\n')
    runCase(`${file}:${text.slice(0, end)}`, head.trim() + '\n' + text.slice(end + 1))
  }
}

/** Runs one sequence of exports on both modules and compares what each step returns. */
function script(name, steps) {
  count.calls++
  same(name, 'calls', both((side) => steps(side)))
}

const wait = "const a = await tools.echo({ n: 1 })\ntext(JSON.stringify(a))"

script('trees', (side) => {
  const { vm } = side
  const out = []
  const tree = vm.zcc_tree(8 << 20, 1000n)
  const cells = [1, 2, 3, 4].map(() => vm.zcc_child(tree, 1 << 20, 300n))
  out.push(cells.map((cell) => cell > 1 && cell !== -1))
  for (const cell of cells.filter((cell) => cell !== -1)) {
    out.push(side.call('zcc_start', cell, empty, 'for (let i = 0; ; i++) if (i === 1e6) break\ntext(1)'))
    out.push(side.report(cell), vm.zcc_limit(cell))
    vm.zcc_close(cell)
  }
  vm.zcc_release(tree)
  return out
})

script('a waiting cell shares its budget', (side) => {
  const { vm } = side
  const cell = vm.zcc_open(memory, checks)
  const out = [vm.zcc_share(cell), side.call('zcc_start', cell, empty, wait)]
  const child = vm.zcc_child(vm.zcc_share(cell), 1 << 20, 5000n)
  out.push(side.call('zcc_start', child, empty, 'text(2)'), side.report(child))
  vm.zcc_close(child)
  out.push(side.call('zcc_resolve', cell, 1, '7', 0), side.report(cell))
  vm.zcc_close(cell)
  return out
})

script('slices', (side) => {
  const { vm } = side
  const cell = vm.zcc_open_sliced(memory, checks, 50n)
  let state = side.call('zcc_start', cell, empty, 'let s = 0\nfor (let i = 0; i < 9999; i++) s += i % 7\ntext(s)')
  let pauses = 0
  while (state === 3 && pauses < 100000) {
    if (++pauses === 5) assert.ok(side.snapshot(cell))
    state = vm.zcc_proceed(cell)
  }
  const out = [state, pauses, side.report(cell), vm.zcc_proceed(cell), vm.zcc_recycle(cell)]
  out.push(side.call('zcc_start', cell, empty, 'text(3)'), side.report(cell))
  vm.zcc_close(cell)
  return out
})

script('sessions', (side) => {
  const { vm } = side
  let cell = vm.zcc_open(memory, checks)
  const turn = (source) => [side.call('zcc_turn', cell, source, 0, checks, 0n, ''), side.report(cell)]
  const out = [side.call('zcc_session_init', cell, empty), turn('var kept = 41\ntext(kept)')]
  const image = side.snapshot(cell)
  vm.zcc_close(cell)
  cell = side.call('zcc_session_thaw', memory, checks, image)
  out.push(image.length, cell > 1, turn('text(++kept)'), turn('throw new Error("x")'), turn(wait), turn('text(1)'))
  out.push(side.call('zcc_turn', cell, 'text(1)', 1, checks, 0n, ''))
  vm.zcc_close(cell)
  return out
})

script('journals and deterministic cells', (side) => {
  const { vm } = side
  const source = 'text(JSON.stringify([Date.now(), Math.random(), performance.now() >= 0]))'
  const out = []
  const journaled = vm.zcc_open(memory, checks)
  vm.zcc_journal(journaled, 1)
  out.push(side.call('zcc_start', journaled, empty, source), side.report(journaled), side.calls.splice(0))
  vm.zcc_close(journaled)
  const fixed = vm.zcc_isolated(memory, checks)
  out.push(vm.zcc_deterministic(fixed, 0n, 5), vm.zcc_deterministic(fixed, 9n, -1), vm.zcc_deterministic(fixed, 9n, 5000))
  out.push(side.call('zcc_start', fixed, empty, source), side.report(fixed), vm.zcc_deterministic(fixed, 9n, 5000))
  vm.zcc_close(fixed)
  return out
})

script('refused arguments', (side) => {
  const { vm } = side
  const out = [vm.zcc_isolated(1, checks), vm.zcc_isolated(memory, 0n), side.call('zcc_thaw', memory, checks, 'no snapshot')]
  const cell = vm.zcc_open(memory, checks)
  out.push(vm.zcc_waiting(cell), Number(vm.zcc_snapshot(cell)), vm.zcc_proceed(cell))
  out.push(side.call('zcc_start', cell, empty, wait), side.call('zcc_resolve', cell, 9, '1', 0))
  out.push(side.call('zcc_resolve', cell, 1, '{', 0), side.report(cell), side.call('zcc_image', 'no image'))
  out.push(Number(side.call('zcc_image_build', memory, '[]')))
  vm.zcc_close(cell)
  return out
})

script('a closed cell gives its handle and memory back', (side) => {
  const { vm } = side
  const out = []
  for (let i = 0; i < 40; i++) {
    const cell = vm.zcc_open(memory, checks)
    out.push(side.call('zcc_start', cell, empty, 'text("x".repeat(3e6).length)'), side.report(cell))
    vm.zcc_close(cell)
  }
  const pages = vm.memory.buffer.byteLength
  return [out, pages < 128 << 20]
})

// The Zig module exports each of these names. The other one may export more.
const missing = sides[0].names.filter((name) => !sides[1].names.includes(name))
if (missing.length > 0) fail('exports', `missing ${missing}`, [])
console.log(JSON.stringify(count))
process.exitCode = count.failures === 0 ? 0 : 1
