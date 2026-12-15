/** @module Compare cell reports on native and Wasm hosts. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

// These hosts never call `zcc_journal`, so the cell reads its own clocks and seed.
function journal() {
  throw new Error('zembed.journal is not enabled')
}

function wasmHost(lib, wasm) {
  const host = new wasi.WASI({ version: 'preview1' })
  const module = new WebAssembly.Module(fs.readFileSync(wasm))
  const instance = new WebAssembly.Instance(module, { ...host.getImportObject(), zembed: { journal, sync } })
  host.initialize(instance)
  const vm = instance.exports
  assert.equal(vm.zcc_lib?.() ?? 0, ['esnext', 'web', 'node'].indexOf(lib))
  const cell = vm.zcc_open(8 << 20, 1000000n)
  assert.ok(cell)
  const capacity = 32 << 10
  const ptr = vm.zcc_allocate(capacity)
  assert.ok(ptr)

  // Only the multipart cell has an entropy provider. Neither host grants file access.
  let multipart
  function sync(ctx, addr, len, out, capacity) {
    const [op, input] = JSON.parse(Buffer.from(vm.memory.buffer, addr, len).toString())
    let answer
    if (op === 'bytes') {
      assert.equal(ctx, multipart)
      assert.equal(input, 8)
      answer = [...crypto.getRandomValues(new Uint8Array(input))]
    } else {
      assert.equal(input, null)
      assert.ok(op === 'info' || op === 'policy', op)
      const info = { connected: true, cwd: '/project', env: { PROJECT: 'local' } }
      answer = op === 'policy' ? {} : ctx === cell ? info : { connected: false, env: {} }
    }
    const bytes = Buffer.from(JSON.stringify(answer))
    assert.ok(bytes.length <= capacity)
    new Uint8Array(vm.memory.buffer, out, bytes.length).set(bytes)
    return bytes.length
  }

  function put(value, offset = 0) {
    const data = Buffer.from(value)
    assert.ok(data.length + offset <= capacity)
    new Uint8Array(vm.memory.buffer, ptr + offset, data.length).set(data)
    return data.length
  }

  const empty = '{"stored":[],"room":1048576}'
  function report(status, handle = cell) {
    const data = Buffer.from(vm.memory.buffer, vm.zcc_report(handle) >>> 0, vm.zcc_report_len(handle))
    return { status, report: JSON.parse(data.toString()) }
  }

  function start(source, handle = cell, context = empty) {
    const size = put(context)
    const status = vm.zcc_start(handle, ptr, size, ptr + size, put(source, size))
    return report(status, handle)
  }

  function resolve(id, value) {
    return report(vm.zcc_resolve(cell, id, ptr + 64, put(JSON.stringify(value), 64), 0))
  }

  function withEntropy(source) {
    multipart = vm.zcc_open(8 << 20, 1000000n)
    assert.ok(multipart)
    vm.zcc_bind(multipart)
    const result = start(source, multipart)
    vm.zcc_close(multipart)
    return result
  }

  function close() {
    vm.zcc_free(ptr, capacity)
    vm.zcc_close(cell)
  }

  return { vm, cell, start, resolve, withEntropy, close }
}

export function open(lib, binary, wasm, entropy) {
  const host = wasmHost(lib, wasm)
  const requests = []
  const expected = []
  let runs = 0

  // Bound each process transcript. Keep consecutive isolation checks in the same process.
  function replay() {
    if (!requests.length) return
    const input = requests.map(r => JSON.stringify(r) + '\n').join('')
    const lines = child.execFileSync(binary, { input, encoding: 'utf8', timeout: 30000 })
    const results = lines.trim().split('\n').map(line => JSON.parse(line))
    assert.equal(results.length, expected.length)
    for (const [i, result] of results.entries()) {
      assert.deepEqual(result, expected[i], requests[i].source?.slice(0, 100))
    }
    requests.length = expected.length = 0
  }

  function check(source, text, exchange) {
    if (requests.length >= 48) replay()
    runs++
    const context = exchange?.grants && JSON.stringify({
      grants: exchange.grants, ordered: true, room: 1048576, stored: [],
    })
    requests.push({ id: 'cell', source, context })
    let result = host.start(source, host.cell, context)
    if (exchange?.call) {
      const { call, value } = exchange
      expected.push({ status: 0, report: { calls: [call], output: [] } })
      assert.deepEqual(result, expected.at(-1))
      requests.push({ id: 'cell', call: call.id, value, failed: false })
      result = host.resolve(call.id, value)
    }
    if (typeof text === 'string') {
      const order = context ? { order: 'o' } : {}
      expected.push({ status: 1, report: { calls: [], output: [{ text, type: 'text' }], ...order } })
    } else expected.push({ status: 2, report: { calls: [], error: text.error, output: [] } })
    assert.deepEqual(result, expected.at(-1), source.slice(0, 100))
    assert.equal(host.vm.zcc_recycle(host.cell), 0)
  }

  function withEntropy(source, text) {
    assert.deepEqual(host.withEntropy(source), {
      status: 1, report: { calls: [], output: [{ text, type: 'text' }] },
    })
    assert.equal(child.execFileSync(entropy, [source], { encoding: 'utf8', timeout: 10000 }), text)
    runs++
  }

  function connected(source, text) {
    host.vm.zcc_bind(host.cell)
    const output = [{ type: 'text', text }]
    assert.deepEqual(host.start(source), { status: 1, report: { calls: [], output } })
  }

  function finish() {
    replay()
    host.close()
    return runs
  }

  return { check, connected, finish, replay, withEntropy }
}
