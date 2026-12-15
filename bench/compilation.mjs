/** @module Paired compile times in one warmed Wasm instance, without VM or host setup. */
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { WASI } from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

const host = new WASI({ version: 'preview1' })
let start, elapsed
function tick(mark) {
  if (mark) elapsed = 1000 * (performance.now() - start)
  else start = performance.now()
}
const mod = new WebAssembly.Module(readFileSync(process.argv[2]))
const instance = new WebAssembly.Instance(mod, { ...host.getImportObject(), probe: { tick }, zembed: { journal } })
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
function sample(typed, chain) {
  const num = typed ? ':number' : ''
  const src = put(chain ? `const n=1; text(${'n<'.repeat(32)}n)` :
    `let n${num}=0;const rows${typed ? ':number[]' : ''}=[42];` +
    `{const hit=rows.filter((x${num})=>x>0);n+=hit[0]${typed ? ' as number' : ''};}`.repeat(32) +
    'text(n)')
  const run = typed ? vm.zcc_start_ts : vm.zcc_start
  return () => {
    elapsed = 0
    assert.equal(run(cell, ...context, ...src), 1)
    assert.ok(elapsed > 0)
    const report = Buffer.from(vm.memory.buffer, vm.zcc_report(cell), vm.zcc_report_len(cell))
    assert.equal(JSON.parse(report).output[0].text, chain ? 'true' : String(42 * 32))
    assert.equal(vm.zcc_recycle(cell), 0)
    return elapsed
  }
}
const median = a => a.toSorted((a, b) => a - b)[a.length >> 1]
for (const chain of [false, true]) {
  const js = sample(false, chain), ts = sample(true, chain)
  const ratios = []
  for (let i = 0; i < 32; i++) {
    const pair = (i % 2 ? [ts, js] : [js, ts]).map(run => median(Array.from({ length: 40 }, run)))
    if (i % 2) pair.reverse()
    if (i >= 7) ratios.push(pair[1] / pair[0])
  }
  const name = chain ? '32 comparisons' : 'typed filter'
  console.log(`${name}: median typed / plain compile time: ${median(ratios).toFixed(3)}`)
  assert.ok(median(ratios) <= 1.25, name)
}
