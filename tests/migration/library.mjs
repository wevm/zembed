/** @module Run the same library conformance and isolation cases on native and Wasm cells. */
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
const capacity = 8192
const ptr = vm.zcc_allocate(capacity)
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
  assert.ok(data.length + offset <= capacity)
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
const differences = []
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
  if (typeof text === 'string') {
    expected.push({ status: 1, report: { calls: [], output: [{ text, type: 'text' }] } })
  } else expected.push({ status: 2, report: { calls: [], error: text.error, output: [] } })
  assert.deepEqual(result, expected.at(-1), source.slice(0, 100))
  assert.equal(vm.zcc_recycle(cell), 0)
}

function fixture(name) {
  return fs.readFileSync(new URL(`./lib/${name}.js`, import.meta.url), 'utf8')
}

// Only synchronous tests use this subset of testharness.js. Count completed callbacks.
function wpt(name, count, failures = []) {
  check(`// ${name}
    let completed = 0
    const failures = []
    function test(run, title) {
      try { run() } catch (error) { failures.push([title, error.message]) }
      completed++
    }
    function assert_equals(actual, expected) {
      if (!Object.is(actual, expected)) throw Error(JSON.stringify({actual, expected}))
    }
    function assert_true(value) { assert_equals(value, true) }
    function assert_false(value) { assert_equals(value, false) }
    function assert_array_equals(actual, expected) {
      assert_true(Array.isArray(actual))
      assert_equals(actual.length, expected.length)
      for (let i = 0; i < expected.length; i++) {
        assert_equals(i in actual, i in expected)
        assert_equals(actual[i], expected[i])
      }
    }
    function assert_throws_js(type, run) {
      try { run() } catch (error) { assert_equals(error.constructor, type); return }
      throw Error('Missing ' + type.name)
    }
    ${fixture(name + '.any')}
    text([completed, failures])`, JSON.stringify([count, failures]))
  for (const [title] of failures) differences.push(`${name}: ${title}`)
}

const sha256 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
const web = `text([typeof fetch, typeof Headers, typeof URL, typeof TextEncoder,
  typeof AbortController, typeof ReadableStream, typeof crypto])`
if (lib === 'esnext') check(web, JSON.stringify(Array(7).fill('undefined')))
else {
  check(web, JSON.stringify([...Array(6).fill('function'), 'object']))
  wpt('urlsearchparams-getall', 2)
  wpt('urlsearchparams-set', 2)
  wpt('urlsearchparams-sort', 17)
  // Opaque paths retain the final space instead of encoding it before a query.
  const title = 'Changing the query of a URL with an opaque path with trailing spaces'
  const mismatch = '{"actual":"space    ","expected":"space   %20"}'
  wpt('urlsearchparams-delete', 8, [[title, mismatch], [title + ' and a fragment', mismatch]])
  wpt('headers-normalize', 3)
  wpt('textdecoder-fatal', 35)
  check(`const controller = new AbortController()
    const events = []
    controller.signal.addEventListener('abort', () => events.push(controller.signal.reason))
    controller.abort('first')
    controller.abort('second')
    text([controller.signal.aborted, events, controller.signal.reason])`,
    '[true,["first"],"first"]')
  check(`const blob = new Blob(['abc', 'def'], {type:'TEXT/PLAIN'})
    const response = new Response(blob.slice(1, -1))
    const copy = response.clone()
    text([blob.type, await response.text(), response.bodyUsed, await copy.text()])`,
    '["text/plain","bcde",true,"bcde"]')
  check(`const stream = new ReadableStream({start(c) { c.enqueue(7); c.close() }})
    const reader = stream.getReader()
    text([stream.locked, (await reader.read()).value, (await reader.read()).done])`,
    '[true,7,true]')
  check(`const bytes = new TextEncoder().encode('abc')
    text(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)).toHex())`, sha256)
  check(`for (const req of [new Request('http://example.org'),
      new Request('https://example.org', {method:'POST'}),
      new Request('https://example.org', {headers:{x:'1'}})]) {
      if (await fetch(req).then(() => true, () => false)) throw Error()
    }
    const res = await fetch('https://example.org/p#fragment')
    text([res.status, await res.text()])`, '[201,"ok"]', { body: 'ok', status: 201 })
}
if (lib === 'node') {
  check(`const path = require('path')
    let count = 0
    const assert = { strictEqual(actual, expected) {
      if (actual !== expected) throw Error(JSON.stringify({actual, expected}))
      count++
    } }
    ${fixture('path-normalize')}
    text(count)`, '19')
  check(`const names = require('module').builtinModules
    if (require('path/posix') !== require('path').posix) throw Error('path.posix')
    for (const name of names) {
      if (require(name) !== require('node:' + name)) throw Error(name)
    }
    text(names.slice().sort())`, JSON.stringify([
      'assert', 'assert/strict', 'buffer', 'child_process', 'crypto', 'events', 'fs', 'fs/promises',
      'module', 'os', 'path', 'path/posix', 'process', 'querystring', 'string_decoder', 'timers',
      'timers/promises', 'url', 'util', 'zlib',
    ]))
  // Node exposes both aliases through import and exposes promises on timers.
  const missing = [
    ['path/posix', 'No such built-in module: path/posix'],
    ['node:path/posix', 'No such built-in module: node:path/posix'],
    ['timers.promises', 'undefined'],
  ]
  check(`const failures = []
    for (const name of require('module').builtinModules) {
      for (const id of [name, 'node:' + name]) {
        try {
          if ((await import(id)).default !== require(id)) failures.push([id, 'wrong default'])
        } catch (e) { failures.push([id, e.message]) }
      }
    }
    if (require('timers').promises !== require('timers/promises')) {
      failures.push(['timers.promises', typeof require('timers').promises])
    }
    text(failures)`, JSON.stringify(missing))
  for (const [name] of missing) differences.push(`node: ${name}`)
  check(`const { format } = require('util')
    text(['42.0', -0, '', Symbol(), Infinity].map(x => format('%d', x)))`,
    '["42","-0","0","NaN","Infinity"]')
  check(`const strict = require('assert/strict')
    require('assert').equal(1, '1')
    try { strict.equal(1, '1') } catch (e) { text([e.name, e.code]) }`,
    '["AssertionError","ERR_ASSERTION"]')
  check(`text(require('crypto').createHash('sha256').update('a').update('bc').digest('hex'))`,
    sha256)
  check(`const { fileURLToPath, pathToFileURL } = require('url')
    const url = pathToFileURL('/a b/#?')
    text([url.href, fileURLToPath(url)])`, '["file:///a%20b/%23%3F","/a b/#?"]')
  check(`const { gunzipSync } = require('zlib')
    const hex = '1f8b0800000000000003cb48cdc9c9070086a6103605000000'
    text(gunzipSync(require('buffer').Buffer.from(hex, 'hex')).toString())`, 'hello')
  check(`const { setTimeout } = require('timers/promises')
    const signal = AbortSignal.abort('stop')
    try { await setTimeout(1, 'late', {signal}) } catch (e) { text([e.name, e.code, e.cause]) }`,
    '["AbortError","ABORT_ERR","stop"]')
  check(`const { once, EventEmitter } = require('events')
    const ee = new EventEmitter()
    const result = once(ee, 'myevent')
    ee.emit('myevent', 42)
    text([await result, ee.listenerCount('error'), ee.listenerCount('myevent')])`, '[[42],0,0]')
  check(`const qs = require('node:querystring')
    const pairs = qs.parse('foo=bar&foo=quux&foo%3Dbaz=bar&foo=baz=bar')
    text([pairs.foo, pairs['foo=baz'], qs.stringify(pairs)])`,
    '[["bar","quux","baz=bar"],"bar","foo=bar&foo=quux&foo=baz%3Dbar&foo%3Dbaz=bar"]')
  check(`const { StringDecoder } = require('string_decoder')
    const bytes = Buffer.from('𤭢')
    for (let i = 1; i < 4; i++) {
      const d = new StringDecoder('utf-8')
      if (d.write(bytes.subarray(0,i)) !== '') throw Error('early')
      if (d.end(bytes.subarray(i)) !== '𤭢') throw Error('split ' + i)
    }
    text(bytes.toString('hex'))`, 'f0a4ada2')
  check(`const codes = []
    for (const run of [() => require('node:net'), () => require('net'),
      () => require('child_process').spawnSync('unavailable')]) {
      try { run() } catch (error) { codes.push(error.code) }
    }
    process.env.LOCAL = 'cell'
    text(codes)`, '["ERR_UNKNOWN_BUILTIN_MODULE","MODULE_NOT_FOUND","ENOSYS"]')
  check(`text([typeof process.env.LOCAL, require('os').tmpdir()])`, '["undefined","/tmp"]')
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
} else {
  check(`text([typeof require,typeof process,typeof Buffer,typeof global,typeof setImmediate])`,
    JSON.stringify(Array(5).fill('undefined')))
  check(`await import('node:fs')`, {
    error: 'SyntaxError: unsupported syntax\n    at <cell>:1:7\n',
  })
}

vm.zcc_free(ptr, capacity)
vm.zcc_close(cell)
const input = requests.map(r => JSON.stringify(r) + '\n').join('')
const lines = child.execFileSync(binary, { input, encoding: 'utf8', timeout: 10000 })
assert.deepEqual(lines.trim().split('\n').map(line => JSON.parse(line)), expected)
const runs = requests.filter(request => request.source).length
process.stderr.write(`${lib}: ${runs} cells each on native and Wasm\n`)
for (const name of differences) process.stderr.write(`Known difference: ${name}\n`)
