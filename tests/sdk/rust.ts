/** @module Run the Rust cell example through its Wasm entry point. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'

const bytes = fs.readFileSync('target/wasm32-unknown-unknown/release/examples/cell.wasm')
const { instance } = await WebAssembly.instantiate(bytes)
const main = instance.exports.main
assert.ok(typeof main === 'function')
assert.equal(main(0, 0), 0)
