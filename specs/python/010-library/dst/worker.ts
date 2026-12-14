/** Run the native worker's line protocol against a fresh Wasm instance. @module */
import * as fs from 'node:fs'
import * as readline from 'node:readline'

type Bridge = {
  memory: WebAssembly.Memory
  py_input: () => number
  py_output: () => number
  py_resume: (length: number) => number
  py_start: (length: number) => number
}

const path = process.argv[2]
if (!path) throw new Error('Expected a Wasm path.')
const module = new WebAssembly.Module(fs.readFileSync(path))
if (WebAssembly.Module.imports(module).length) throw new Error('Unexpected host import.')
const vm = new WebAssembly.Instance(module).exports as Bridge
for await (const line of readline.createInterface({ input: process.stdin })) {
  const bytes = Buffer.from(line)
  if (bytes.length > 256 * 1024) throw new Error('Input exceeds the worker frame.')
  new Uint8Array(vm.memory.buffer, vm.py_input(), bytes.length).set(bytes)
  const length = 'id' in JSON.parse(line) ? vm.py_resume(bytes.length) : vm.py_start(bytes.length)
  process.stdout.write(length ? `${Buffer.from(vm.memory.buffer, vm.py_output(), length)}\n` : 'null\n')
}
