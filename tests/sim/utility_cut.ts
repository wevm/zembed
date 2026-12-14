/** @module Cut the writer after a drain, then deliver the pending count in Wasm. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as fs from 'node:fs'

const module = new WebAssembly.Module(fs.readFileSync(process.argv[3]!))
assert.deepEqual(WebAssembly.Module.imports(module), [])
type Host = {
  memory: WebAssembly.Memory
  prepare(): number
  resumeCount(count: number): number
  size(): number
}
const host = new WebAssembly.Instance(module).exports as Host
const memory = Buffer.from(host.memory.buffer)
const offset = host.prepare()
assert.notEqual(offset, 0)
const writer = child.spawn(process.argv[2]!, [], { timeout: 10000 })
const exit = events.once(writer, 'exit')
const chunks: Buffer[] = []
let received = 0
writer.stdout.on('data', (chunk: Buffer) => {
  chunks.push(chunk)
  received += chunk.length
  if (received === host.size()) writer.kill('SIGKILL')
})
assert.deepEqual(await exit, [null, 'SIGKILL'])
const image = Buffer.concat(chunks)
assert.deepEqual(image, memory.subarray(offset, offset + host.size()))
const restored = new WebAssembly.Instance(module).exports as Host
const target = Buffer.from(restored.memory.buffer)
target.set(image, offset)
assert.equal(restored.resumeCount(5), 0)
const suffix = restored.resumeCount(2)
assert.notEqual(suffix, 0)
assert.equal(target.toString('utf8', suffix, suffix + 2), '0\n')
