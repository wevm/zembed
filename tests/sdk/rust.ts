/** @module Run the Rust examples without a host runtime. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'

for (const name of ['cell', 'files', 'fork', 'jobs', 'mounts', 'network', 'recovery', 'store']) {
  const bytes = fs.readFileSync(`target/wasm32-unknown-unknown/release/examples/${name}.wasm`)
  const { instance } = await WebAssembly.instantiate(bytes)
  const main = instance.exports.main
  assert.ok(typeof main === 'function')
  assert.equal(main(0, 0), 0, name)
}
