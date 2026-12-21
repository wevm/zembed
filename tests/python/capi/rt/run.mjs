// Runs the C runtime's test program in its wasm host and compares the output with the same
// program built against the host's libc. Usage: node run.mjs HOST.wasm REFERENCE
import * as fs from 'node:fs'

const [module, reference] = process.argv.slice(2)
const { instance } = await WebAssembly.instantiate(fs.readFileSync(module), {})
const length = instance.exports.run()
const bytes = new Uint8Array(instance.exports.memory.buffer, instance.exports.output(), length)
const actual = new TextDecoder().decode(bytes)
const expected = fs.readFileSync(reference, 'utf8')
if (actual !== expected) {
  process.stderr.write(`the runtime printed:\n${actual}\nthe host's libc printed:\n${expected}\n`)
  process.exit(1)
}
