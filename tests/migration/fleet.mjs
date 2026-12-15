/** @module Exercise multiple cells in one WASI memory across a checkpoint and two reuse cycles. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

const host = new wasi.WASI({ version: 'preview1' })
const module = new WebAssembly.Module(fs.readFileSync(process.argv[2]))
const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal } })
host.initialize(instance)
const vm = instance.exports
const count = Number(process.argv[3] ?? 128)
assert.ok(Number.isInteger(count) && count > 0 && count <= 512)
const heap = 1 << 20
const ptr = vm.zcc_allocate(1024)
assert.ok(ptr)

function put(text, offset = 0) {
  const data = Buffer.from(text)
  new Uint8Array(vm.memory.buffer, ptr + offset, data.length).set(data)
  return data.length
}

function sample(phase) {
  const rss = process.memoryUsage.rss() / 1024
  const linear = vm.memory.buffer.byteLength / 1024
  process.stdout.write(`${phase}: ${count} cells, ${rss} KiB RSS, ${linear} KiB linear\n`)
  return linear
}

const context = put('{"stored":[],"room":1048576}')
function run() {
  const cells = Array.from({ length: count }, () => vm.zcc_open(heap, 1000000n))
  assert.ok(cells.every(Boolean))
  for (const [i, cell] of cells.entries()) {
    const len = put(`if ('tag' in []) throw Error('leak'); Array.prototype.tag=${i};
      await tools.echo(0); text(String([].tag))`, 64)
    assert.equal(vm.zcc_start(cell, ptr, context, ptr + 64, len), 0)
  }
  sample('waiting')
  const snapshot = vm.zcc_snapshot(cells[0])
  assert.ok(snapshot)
  const data = Number(snapshot & 0xffffffffn)
  const size = Number(snapshot >> 32n)
  vm.zcc_close(cells[0])
  cells[0] = vm.zcc_thaw(heap, 1000000n, data, size)
  assert.ok(cells[0])
  vm.zcc_free(data, size)
  for (const [i, cell] of cells.entries()) {
    assert.equal(vm.zcc_resolve(cell, 1, ptr + 64, put('1', 64), 0), 1)
    // JavaScript reads Wasm i32 results above 2 GiB as negative numbers.
    const report = Buffer.from(vm.memory.buffer, vm.zcc_report(cell) >>> 0, vm.zcc_report_len(cell))
    assert.equal(JSON.parse(report.toString()).output[0].text, String(i))
    assert.equal(vm.zcc_recycle(cell), 0)
    const len = put("if ('tag' in []) throw Error('leak')", 64)
    assert.equal(vm.zcc_start(cell, ptr, context, ptr + 64, len), 1)
  }
  const peak = sample('recycled')
  for (const cell of cells) vm.zcc_close(cell)
  return peak
}

const base = sample('base')
const first = run()
const second = run()
vm.zcc_free(ptr, 1024)
// One 4 MiB allocator class per core block plus 64 KiB per cell and shared workspace.
assert.ok(first <= base + count * (4096 + 64) + 8192, 'per-cell realm allocation')
assert.ok(second <= first + 1024, 'linear memory grew across identical fleets')
