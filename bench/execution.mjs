/** @module Serve the benchmark driver's cell protocol with the shipped Wasm reactor. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as readline from 'node:readline'
import * as wasi from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

const [, , path, action, file, argument] = process.argv
const host = new wasi.WASI({ version: 'preview1' })
const module = new WebAssembly.Module(fs.readFileSync(path))
const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal } })
host.initialize(instance)
const vm = instance.exports
const limits = [64 << 20, 1000000n]
const empty = '{"stored":[],"room":1048576}'

function put(text) {
  const bytes = Buffer.from(text)
  const ptr = vm.zcc_allocate(bytes.length)
  assert.ok(ptr)
  new Uint8Array(vm.memory.buffer, ptr, bytes.length).set(bytes)
  return [ptr, bytes.length]
}

// Exclude Node startup, module compilation, pipe waits and host serialization.
async function run(cell) {
  let elapsed = 0n
  let waiting = false
  for await (const line of readline.createInterface({ input: process.stdin })) {
    if (!line) {
      assert.ok(!waiting && elapsed > 0n)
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
  assert.ok(!waiting)
}

// Transfer the snapshot between processes so thaw cannot inherit the writer's peak.
function write(cell) {
  const context = put(empty)
  const source = put(action === 'shared' ? file : argument)
  const start = process.hrtime.bigint()
  assert.equal(vm.zcc_start(cell, ...context, ...source), 0)
  const packed = vm.zcc_snapshot(cell)
  const elapsed = process.hrtime.bigint() - start
  assert.ok(packed)
  const image = [Number(packed & 0xffffffffn), Number(packed >> 32n)]
  if (action === 'shared') process.stdout.write(`${elapsed}\n`)
  else fs.writeFileSync(file, Buffer.from(vm.memory.buffer, ...image))
  for (const buffer of [context, source]) vm.zcc_free(...buffer)
  return image
}

function thaw(image) {
  const answer = put('1')
  const start = process.hrtime.bigint()
  const cell = vm.zcc_thaw(...limits, ...image)
  assert.ok(cell)
  assert.equal(vm.zcc_resolve(cell, 1, ...answer, 0), 1)
  const elapsed = process.hrtime.bigint() - start
  const report = Buffer.from(vm.memory.buffer, vm.zcc_report(cell), vm.zcc_report_len(cell))
  assert.equal(JSON.parse(report).output[0].text, argument)
  vm.zcc_close(cell)
  for (const buffer of [image, answer]) vm.zcc_free(...buffer)
  return elapsed
}

if (action === 'thaw') thaw(put(fs.readFileSync(file)))
else {
  const cell = vm.zcc_open(...limits)
  assert.ok(cell)
  if (action !== 'write') await run(cell)
  const image = action ? write(cell) : null
  vm.zcc_close(cell)
  if (action === 'shared') process.stdout.write(`${thaw(image)}\n`)
  else if (image) vm.zcc_free(...image)
}
