/** @module Run one sequential HTTPS batch with or without the Zig Wasm planner. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as https from 'node:https'

const [, , variant, phase, count, port, cert] = process.argv
const ca = fs.readFileSync(cert)
const agent = new https.Agent({ keepAlive: true, maxSockets: 1 })
const url = 'https://local.test/'
const limit = 65536
const direct = { url, method: 'GET', body: '', headers: {}, maxResponseBytes: limit }
const expected = Buffer.alloc(1024, 97)

function load() {
  const bytes = fs.readFileSync('zig-out/bin/zembed-net.wasm')
  return new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports
}

function plan(vm) {
  const input = Buffer.from(JSON.stringify({
    hosts: ['local.test'], methods: ['GET'], argv: ['curl', url], stdin: '',
    maxRequestBytes: limit, maxResponseBytes: limit, maxRedirects: 5, previous: [],
  }))
  const ptr = vm.znet_alloc(input.length)
  const out = vm.znet_alloc(limit)
  assert.ok(ptr)
  assert.ok(out)
  try {
    Buffer.from(vm.memory.buffer, ptr, input.length).set(input)
    const size = vm.znet_plan(ptr, input.length, out, limit)
    assert.ok(size > 0 && size <= limit)
    return JSON.parse(Buffer.from(vm.memory.buffer, out, size).toString())
  } finally {
    vm.znet_free(out, limit)
    vm.znet_free(ptr, input.length)
  }
}

async function batch(vm, n) {
  const cpu = process.cpuUsage()
  const start = performance.now()
  for (let i = 0; i < n; i++) {
    const request = vm ? plan(vm) : direct
    assert.equal(request.url, url)
    assert.equal(request.method, 'GET')
    assert.equal(request.body, '')
    assert.equal(Object.keys(request.headers).length, 0)
    assert.equal(request.maxResponseBytes, limit)

    // Keep the TLS identity and Host independent of the random loopback port.
    const response = await new Promise((resolve, reject) => {
      https.get(request.url, {
        agent, ca, family: 4, port, headers: { host: 'local.test' }, method: request.method,
        lookup: (_, options, callback) => callback(null, '127.0.0.1', 4),
        signal: AbortSignal.timeout(5000),
      }, resolve).on('error', reject)
    })
    assert.equal(response.statusCode, 200)
    const chunks = []
    let length = 0
    for await (const chunk of response) {
      length += chunk.length
      assert.ok(length <= request.maxResponseBytes)
      if (phase === 'warm') chunks.push(chunk)
      else process.stdout.write(chunk)
    }
    assert.equal(length, expected.length)
    if (phase === 'warm') assert.ok(Buffer.concat(chunks).equals(expected))
  }
  if (phase !== 'warm') return
  const wallMs = performance.now() - start
  const usage = process.cpuUsage(cpu)
  return { wallMs, cpuMs: (usage.user + usage.system) / 1000, rssKiB: process.resourceUsage().maxRSS }
}

const vm = variant === 'zig' ? load() : null
if (phase === 'warm') await batch(vm, 10)
const result = await batch(vm, Number(count))
agent.destroy()
if (result) process.stdout.write(JSON.stringify(result))
