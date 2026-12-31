/** @module Exchange cells that pause or wait between processes of the native cell and of the Wasm module. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as url from 'node:url'
import * as wasi from 'node:wasi'

// node check.mjs SNAP CELL
//
// SNAP is `cell-snap` (blood/apps/cell_snap/exchange.blood) and CELL is `zembed-cell.wasm`. Each step runs in
// a process of its own, so the next host holds nothing but the snapshot.
const [, , snap, cell, ...step] = process.argv
const loops = url.fileURLToPath(new URL('loops.js', import.meta.url))
const buffers = url.fileURLToPath(new URL('buffers.js', import.meta.url))
const memory = 64 << 20
const checks = 1000000n

if (step.length) {
  process.stdout.write(wasmStep(step))
} else {
  // A slice of each size ends in the loop of its function.
  const slices = [['15006', 'sum'], ['50003', 'fold'], ['70001', 'reconcile'], ['89003', 'aggregate']]
  const native = [snap, 'exchange']
  const wasm = [process.execPath, '--no-warnings', url.fileURLToPath(import.meta.url), snap, cell]
  const run = ([file, ...args], more, input) =>
    child.execFileSync(file, [...args, ...more], { input, maxBuffer: 8 << 20, timeout: 20_000 })

  const finish = (host, input) => {
    const [first, second, ...rest] = run(host, ['finish'], input).toString().split('\n')
    assert.equal(second, first)
    assert.deepEqual(rest, [''])
    return JSON.parse(first)
  }
  // The sum of 1 through 10000 plus 37, then 512 runs of 0 through 7 plus the last 7. The ledger adds twice
  // each index, so its balance is 7 + 4095 * 4096. The getter adds 12345 - 713 once. The rows drop 897 + 3
  // from 1024 * (1023 / 2 + 3).
  const computed = '50005037:14343:13:16773127:537580:1'
  const last = Math.imul(65536, 2654435761) >>> 0
  const starts = [...slices.map(slice => ['pause', ...slice, loops]), ['wait', loops]]
  const spent = new Set()

  for (const to of [native, wasm]) {
    // The module settles a call on another path than the native build, which costs other fuel, so the fuel
    // left at the second call is compared among the runs that end on one host.
    let reference
    for (const from of [native, wasm]) {
      for (const args of starts) {
        const stops = finish(to, run(from, args))
        const [first, second, end] = stops
        assert.equal(stops.length, 3)
        assert.deepEqual(first.report.calls, [{ id: 1, input: '12', tool: 'echo' }])
        assert.deepEqual(first.report.output, [])
        assert.deepEqual(second.report.calls, [{ id: 2, input: '13', tool: 'echo' }])
        assert.deepEqual(second.report.output, [{ text: computed, type: 'text' }])
        assert.deepEqual(end.report.calls, [])
        assert.deepEqual(end.report.output, [])
        reference ??= stops
        assert.deepEqual(stops, reference, args.join(' '))
        spent.add(first.fuel)
      }
      const waiting = run(from, ['wait', buffers])
      assert.ok(waiting.length < 384 * 1024, `dead buffer survived: ${waiting.length} bytes`)
      const [, end] = finish(to, waiting)
      assert.deepEqual(end.report, {
        calls: [],
        output: [{ text: `2246822519:2654435761:${last}:12`, type: 'text' }],
      })
    }
  }
  // Every loop ends before the first call. A host that lost or repeated an instruction of one leaves other fuel.
  assert.equal(spent.size, 1, `the loops left ${[...spent].join(', ')} of their fuel`)
  process.stdout.write(
    `${4 * (starts.length + 1)} exchanges between the native and the Wasm host, two branches each: ${computed}\n`,
  )
}

/** The fuel a snapshot holds with its overdraft, at the offsets blood/js/snapshot/snapshot.blood writes. */
function fuel(snapshot) {
  assert.equal(snapshot.readUInt32LE(10), 0x7a6a7372)
  assert.equal(snapshot.readUInt32LE(14), 13)
  return Number(snapshot.readBigUInt64LE(54) + snapshot.readBigUInt64LE(62))
}

/** One step on the module, as `cell-snap exchange` runs it on the native cell. */
function wasmStep([name, ...args]) {
  const host = new wasi.WASI({ version: 'preview1' })
  const module = new WebAssembly.Module(fs.readFileSync(cell))
  const journal = () => assert.fail('no cell of this check journals')
  const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal } })
  host.initialize(instance)
  const vm = instance.exports
  const [waiting, done, , paused] = [0, 1, 2, 3]

  function put(bytes) {
    const at = vm.zcc_allocate(bytes.length)
    assert.ok(at)
    new Uint8Array(vm.memory.buffer, at, bytes.length).set(bytes)
    return [at, bytes.length]
  }

  function snapshot(handle) {
    const packed = vm.zcc_snapshot(handle)
    assert.ok(packed)
    const at = Number(packed & 0xffffffffn)
    return Buffer.from(new Uint8Array(vm.memory.buffer, at, Number(packed >> 32n)))
  }

  function report(handle) {
    const at = vm.zcc_report(handle) >>> 0
    return JSON.parse(Buffer.from(vm.memory.buffer, at, vm.zcc_report_len(handle)).toString())
  }

  if (name !== 'finish') {
    const slice = name === 'pause' ? BigInt(args[0]) : 0n
    const handle = vm.zcc_open_sliced(memory, checks, slice)
    assert.ok(handle)
    assert.equal(vm.zcc_deterministic(handle, 1n, 0), 0)
    const context = put(Buffer.from('{"stored":[],"room":1048576}'))
    const state = vm.zcc_start(handle, ...context, ...put(fs.readFileSync(args.at(-1))))
    assert.equal(state, name === 'pause' ? paused : waiting)
    return snapshot(handle)
  }

  // Neither branch shares loop state with the other, so both thaw before the first one runs.
  const input = put(fs.readFileSync(0))
  const branches = [0, 1].map(() => vm.zcc_thaw(memory, checks, ...input))
  let out = ''
  for (const handle of branches) {
    assert.ok(handle > 1)
    const stops = []
    // A thawed cell that waits has its report, and one that paused has to run on.
    let state = vm.zcc_report_len(handle) ? waiting : vm.zcc_proceed(handle)
    for (let left = 128; state !== done && left; left--) {
      if (state === paused) {
        state = vm.zcc_proceed(handle)
        continue
      }
      assert.equal(state, waiting)
      // A thawed cell still waits on its first call, and must not run it again.
      if (!stops.length) assert.equal(vm.zcc_waiting(handle), 0)
      stops.push({ fuel: fuel(snapshot(handle)), report: report(handle) })
      state = vm.zcc_resolve(handle, stops.length, ...put(Buffer.from('12')), 0)
    }
    assert.equal(state, done)
    stops.push({ report: report(handle) })
    out += JSON.stringify(stops) + '\n'
  }
  return out
}
