/** @module Serve the benchmark driver's cell protocol with the shipped Wasm reactor. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as readline from 'node:readline'
import * as wasi from 'node:wasi'

const [, , path, snapshot, expected] = process.argv
const host = new wasi.WASI({ version: 'preview1' })
const module = new WebAssembly.Module(fs.readFileSync(path))
const instance = new WebAssembly.Instance(module, host.getImportObject())
host.initialize(instance)
const vm = instance.exports
const limits = [64 << 20, 1000000n]
const empty = '{"stored":[],"room":1048576}'
const cell = vm.zcc_open(...limits)
assert.ok(cell)

function put(text) {
  const bytes = Buffer.from(text)
  const ptr = vm.zcc_allocate(bytes.length)
  assert.ok(ptr)
  new Uint8Array(vm.memory.buffer, ptr, bytes.length).set(bytes)
  return [ptr, bytes.length]
}

// Exclude Node startup, module compilation, pipe waits and host serialization.
let elapsed = 0n
let waiting = false
for await (const line of readline.createInterface({ input: process.stdin })) {
  // A blank line ends one script or a whole multi-cell session.
  if (!line) {
    assert.ok(!waiting)
    assert.ok(elapsed > 0n)
    process.stdout.write(`${elapsed}\n`)
    elapsed = 0n
    continue
  }
  const request = JSON.parse(line)
  assert.equal(waiting, request.call !== undefined)
  const data = put(request.source ?? JSON.stringify(request.value))
  const context = waiting ? null : put(request.context ?? empty)
  const start = process.hrtime.bigint()
  const status = waiting
    ? vm.zcc_resolve(cell, request.call, ...data, 0)
    : vm.zcc_start(cell, ...context, ...data)
  elapsed += process.hrtime.bigint() - start
  vm.zcc_free(...data)
  if (context) vm.zcc_free(...context)

  const report = Buffer.from(vm.memory.buffer, vm.zcc_report(cell), vm.zcc_report_len(cell))
  process.stdout.write(`{"status":${status},"report":${report}}\n`)
  waiting = status === 0
  if (status === 1) assert.equal(vm.zcc_recycle(cell), 0)
}
assert.equal(elapsed, 0n)

// Split at the same wait as cell-snap. Thaw includes settlement and completion.
const context = put(empty)
const source = put(snapshot)
const start = process.hrtime.bigint()
assert.equal(vm.zcc_start(cell, ...context, ...source), 0)
const packed = vm.zcc_snapshot(cell)
const write = process.hrtime.bigint() - start
assert.ok(packed)
vm.zcc_close(cell)
const image = [Number(packed & 0xffffffffn), Number(packed >> 32n)]
const answer = put('1')
const resume = process.hrtime.bigint()
const restored = vm.zcc_thaw(...limits, ...image)
assert.ok(restored)
assert.equal(vm.zcc_resolve(restored, 1, ...answer, 0), 1)
const thaw = process.hrtime.bigint() - resume
const ptr = vm.zcc_report(restored)
const report = Buffer.from(vm.memory.buffer, ptr, vm.zcc_report_len(restored))
assert.equal(JSON.parse(report).output[0].text, expected)
vm.zcc_close(restored)
for (const buffer of [context, source, image, answer]) vm.zcc_free(...buffer)
process.stdout.write(`${write}\n${thaw}\n`)
