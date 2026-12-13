/** @module Check library isolation and the fetch wire contract on native and Wasm cells. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

const [, , lib, binary, wasm] = process.argv
const host = new wasi.WASI({ version: 'preview1' })
const module = new WebAssembly.Module(fs.readFileSync(wasm))
const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { sync } })
host.initialize(instance)
const vm = instance.exports
assert.equal(vm.zcc_lib?.() ?? 0, ['esnext', 'web', 'node'].indexOf(lib))
const cell = vm.zcc_open(8 << 20, 1000000n)
assert.ok(cell)
const ptr = vm.zcc_allocate(4096)
assert.ok(ptr)

// A connected workspace grants no file operations. Temporary files must still work.
function sync(ctx, addr, len, out, capacity) {
  assert.equal(ctx, cell)
  const [op, input] = JSON.parse(Buffer.from(vm.memory.buffer, addr, len).toString())
  assert.equal(input, null)
  assert.ok(op === 'info' || op === 'policy', op)
  const info = { connected: true, cwd: '/project', env: { PROJECT: 'local' } }
  const bytes = Buffer.from(JSON.stringify(op === 'info' ? info : {}))
  assert.ok(bytes.length <= capacity)
  new Uint8Array(vm.memory.buffer, out, bytes.length).set(bytes)
  return bytes.length
}

function put(value, offset = 0) {
  const data = Buffer.from(value)
  assert.ok(data.length + offset <= 4096)
  new Uint8Array(vm.memory.buffer, ptr + offset, data.length).set(data)
  return data.length
}

const context = put('{"stored":[],"room":1048576}')
function report(status) {
  const data = Buffer.from(vm.memory.buffer, vm.zcc_report(cell) >>> 0, vm.zcc_report_len(cell))
  return { status, report: JSON.parse(data.toString()) }
}

const requests = []
const expected = []
function check(source, text, value) {
  requests.push({ id: 'cell', source })
  let result = report(vm.zcc_start(cell, ptr, context, ptr + 64, put(source, 64)))
  if (value) {
    const calls = [{ id: 1, input: '{"url":"https://example.org/p"}', tool: '__zembedFetch' }]
    expected.push({ status: 0, report: { calls, output: [] } })
    assert.deepEqual(result, expected.at(-1))
    requests.push({ id: 'cell', call: 1, value, failed: false })
    result = report(vm.zcc_resolve(cell, 1, ptr + 64, put(JSON.stringify(value), 64), 0))
  }
  expected.push({ status: 1, report: { calls: [], output: [{ text, type: 'text' }] } })
  assert.deepEqual(result, expected.at(-1))
  assert.equal(vm.zcc_recycle(cell), 0)
}

if (lib === 'esnext') check('text(typeof fetch)', 'undefined')
else {
  check(`const bytes = new TextEncoder().encode('abc')
    text(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)).toHex())`,
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
  check(`for (const req of [new Request('http://example.org'),
      new Request('https://example.org', {method:'POST'}),
      new Request('https://example.org', {headers:{x:'1'}})]) {
      if (await fetch(req).then(() => true, () => false)) throw Error()
    }
    const res = await fetch('https://example.org/p#fragment')
    text([res.status, await res.text()])`, '[201,"ok"]', { body: 'ok', status: 201 })
}
if (lib === 'node') {
  check(`const fs = require('node:fs')
    fs.writeFileSync('a', Buffer.from('private'))
    text([process.cwd(), await (await import('fs/promises')).readFile('a','utf8')])`,
    '["/work","private"]')
  check(`text(require('fs').existsSync('a'))`, 'false')
  vm.zcc_bind(cell)
  const source = `const fs = require('fs')
    fs.writeFileSync('/tmp/a', 'one')
    fs.renameSync('/tmp/a', '/tmp/b')
    fs.appendFileSync('/tmp/b', 'two')
    text([process.cwd(), process.env.PROJECT, fs.readFileSync('/tmp/b','utf8')])`
  const result = report(vm.zcc_start(cell, ptr, context, ptr + 64, put(source, 64)))
  const output = [{ type: 'text', text: '["/project","local","onetwo"]' }]
  assert.deepEqual(result, { status: 1, report: { calls: [], output } })
} else check(`text([typeof require,typeof process,typeof Buffer])`,
  '["undefined","undefined","undefined"]')

vm.zcc_free(ptr, 4096)
vm.zcc_close(cell)
const input = requests.map(r => JSON.stringify(r) + '\n').join('')
const lines = child.execFileSync(binary, { input, encoding: 'utf8', timeout: 10000 })
assert.deepEqual(lines.trim().split('\n').map(line => JSON.parse(line)), expected)
