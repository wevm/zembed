/** Run one Wasm isolate in a disposable process for the Python delivery checks. @module */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as readline from 'node:readline'

type Bridge = {
  memory: WebAssembly.Memory
  py_input(): number
  py_output(): number
  py_resume(length: number): number
  py_start(length: number): number
}

const image = fs.readFileSync('zig-out/bin/zembed-python.wasm')
const module = new WebAssembly.Module(image)
assert.deepEqual(WebAssembly.Module.imports(module), [])
const vm = new WebAssembly.Instance(module).exports as unknown as Bridge

for await (const line of readline.createInterface({ input: process.stdin })) {
  const input = Buffer.from(line)
  assert.ok(input.length <= 256 << 10)
  new Uint8Array(vm.memory.buffer, vm.py_input(), input.length).set(input)
  const frame: unknown = JSON.parse(line)
  assert.ok(frame && typeof frame === 'object')
  const length = 'argv' in frame ? vm.py_start(input.length) : vm.py_resume(input.length)
  const out = new Uint8Array(vm.memory.buffer, vm.py_output(), length)
  process.stdout.write(
    (length ? new TextDecoder('utf8', { fatal: true }).decode(out) : 'null') + '\n',
  )
}
