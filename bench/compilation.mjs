/**
 * @module Paired compile times of `zembed-cell-ts.wasm` in one warmed instance, typed beside plain. Each
 * source throws first, so a start compiles it and runs none of it. The time of an empty source that throws,
 * the start's own cost, is taken off both.
 */
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { WASI } from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

const host = new WASI({ version: 'preview1' })
const mod = new WebAssembly.Module(readFileSync(process.argv[2]))
const instance = new WebAssembly.Instance(mod, { ...host.getImportObject(), zembed: { journal } })
host.initialize(instance)
const vm = instance.exports
const cell = vm.zcc_open(16 << 20, 1000000n)
assert.ok(cell)
function put(source) {
  const bytes = Buffer.from(source)
  const ptr = vm.zcc_allocate(bytes.length)
  assert.ok(ptr)
  new Uint8Array(vm.memory.buffer, ptr, bytes.length).set(bytes)
  return [ptr, bytes.length]
}
const context = put('{"stored":[],"room":1048576}')
function program(typed, chain) {
  const num = typed ? ':number' : ''
  return chain ? `const n=1; text(${'n<'.repeat(32)}n)` :
    `let n${num}=0;const rows${typed ? ':number[]' : ''}=[42];` +
    `{const hit=rows.filter((x${num})=>x>0);n+=hit[0]${typed ? ' as number' : ''};}`.repeat(32) +
    'text(n)'
}

// Runs a source in the cell and returns its microseconds and its report.
function run(typed, src, status) {
  const start = performance.now()
  const got = (typed ? vm.zcc_start_ts : vm.zcc_start)(cell, ...context, ...src)
  const elapsed = 1000 * (performance.now() - start)
  assert.equal(got, status)
  const report = Buffer.from(vm.memory.buffer, vm.zcc_report(cell) >>> 0, vm.zcc_report_len(cell))
  const out = JSON.parse(report)
  assert.equal(vm.zcc_recycle(cell), 0)
  return [elapsed, out]
}

const median = a => a.toSorted((a, b) => a - b)[a.length >> 1]
for (const chain of [false, true]) {
  const samples = [false, true].map(typed => {
    const [, report] = run(typed, put(program(typed, chain)), 1)
    assert.equal(report.output[0].text, chain ? 'true' : String(42 * 32))
    const whole = put(`throw 0;${program(typed, chain)}`)
    const empty = put('throw 0;')
    return () => run(typed, whole, 2)[0] - run(typed, empty, 2)[0]
  })
  const ratios = []
  for (let i = 0; i < 32; i++) {
    const pair = (i % 2 ? samples.toReversed() : samples).map(one => median(Array.from({ length: 40 }, one)))
    if (i % 2) pair.reverse()
    assert.ok(pair.every(time => time > 0))
    if (i >= 7) ratios.push(pair[1] / pair[0])
  }
  const name = chain ? '32 comparisons' : 'typed filter'
  console.log(`${name}: median typed / plain compile time: ${median(ratios).toFixed(3)}`)
  assert.ok(median(ratios) <= 1.25, name)
}
