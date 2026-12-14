/** @module Measure scoped SQLite network claims, finishes and saved replies on loopback. */
import * as assert from 'node:assert/strict'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import * as current from '../../.zig-cache/network/current.mjs'
import * as prior from '../../.zig-cache/network/prior.mjs'
import { fixture } from './fixture.mjs'

const rounds = Number(process.argv[2] ?? 12)
assert.ok(Number.isInteger(rounds) && rounds >= 2 && rounds <= 100 && rounds % 2 === 0)
const vary = process.argv[3] === 'vary'
const cache = '.zig-cache/network'
const count = 50
const image = fs.readFileSync('zig-out/bin/zembed-net.wasm')
const module = new WebAssembly.Module(image)
const wasmSha256 = crypto.hash('sha256', image)
const clients = { prior, current }
const hashes = Object.fromEntries(Object.keys(clients).map(variant => [
  variant, crypto.hash('sha256', fs.readFileSync(`${cache}/${variant}.mjs`)),
]))
if (hashes.prior === hashes.current) process.stderr.write('Both SDK bundles are identical.\n')
const workloads = {
  git: { argv: ['git', 'ls-remote', '--heads', 'https://local.test/repo.git'] },
  post: {
    argv: ['curl', '-s', '--data-binary', '@-', 'https://local.test/echo'],
    stdin: Uint8Array.from({ length: 32768 }, (_, i) => i),
  },
}
using dir = fs.mkdtempDisposableSync(`${cache}/durable-`)
const server = await fixture(dir.path)

async function dispatch(hop) {
  const url = new URL(hop.url)
  assert.equal(url.origin, 'https://local.test')
  const response = await new Promise((resolve, reject) => {
    const req = http.request({
      agent: false, host: '127.0.0.1', port: server.port, path: url.pathname + url.search,
      method: hop.method, signal: hop.signal,
      headers: { ...Object.fromEntries(hop.headers), host: url.host, connection: 'close' },
    }, resolve)
    req.on('error', reject)
    req.end(hop.body)
  })
  assert.ok(Number(response.headers['content-length']) <= hop.maxResponseBytes)
  const body = Buffer.concat(await response.toArray())
  assert.equal(body.length, Number(response.headers['content-length']))
  return {
    body, headers: Object.entries(response.headers), protocol: `HTTP/${response.httpVersion}`,
    reason: response.statusMessage, status: response.statusCode,
  }
}

async function measure(scope, options) {
  const { name, size, times, expected, sends } = options
  const replies = []
  const samples = []
  const start = performance.now()
  for (let i = 0; i < size; i++) {
    const before = performance.now()
    const reply = await scope.net.request({
      ...workloads[name], id: String(i % count), timeoutMs: 5000,
      ...(vary ? { maxResponseBytes: 65536 - (i % count) } : {}),
    })
    samples.push(performance.now() - before)
    replies.push(reply)
  }
  const batchMs = performance.now() - start
  for (const reply of replies) {
    assert.equal(reply.status, 200)
    assert.equal(reply.redirects, 0)
    assert.ok(expected.equals(reply.body))
  }
  const output = replies.slice(0, sends).map(reply => {
    if (name === 'post') return reply.body
    const ref = Buffer.from(reply.body).toString().match(/([a-f0-9]{40}) refs\/heads\/main/)
    return Buffer.from(`${ref[1]}\trefs/heads/main\n`)
  })
  server.check(name, sends, Buffer.concat(output))
  assert.equal(times.claims, size)
  assert.equal(times.finishes, sends)
  samples.sort((a, b) => a - b)
  return { size, sends, batchMs, p95Ms: samples[Math.ceil(size * 0.95) - 1], ...times }
}

async function batch(sdk, options) {
  const { name, path } = options
  const expected = server.check(name, 0, Buffer.alloc(0))
  using journal = sdk.Net.sqlite({ owner: 'bench', create: count, path })
  const zero = { claimMs: 0, finishMs: 0, claims: 0, finishes: 0 }
  const times = { ...zero }
  const permissions = { net: ['local.test'] }
  await using os = await sdk.Os.create({
    host: {
      binding: `loopback:${server.port}`, fetch: dispatch, module, methods: ['GET', 'POST'],
      async claim(effect) {
        const start = performance.now()
        const result = await journal.claim(effect)
        times.claimMs += performance.now() - start
        times.claims++
        return result
      },
      async finish(effect, outcome) {
        const start = performance.now()
        await journal.finish(effect, outcome)
        times.finishMs += performance.now() - start
        times.finishes++
      },
    },
    limits: { networkRequests: count }, permissions,
  })
  const scope = os.scope({ permissions })
  const fresh = await measure(scope, { name, size: count, sends: count, times, expected })
  Object.assign(times, zero)
  const replay = await measure(scope, { name, size: count * 5, sends: 0, times, expected })
  using db = new sql.DatabaseSync(path, { readOnly: true })
  assert.equal(db.prepare('PRAGMA journal_mode').get().journal_mode, 'wal')
  const quota = db.prepare('SELECT ceiling, used FROM zembed_net_owners').get()
  assert.equal(quota.ceiling, count)
  assert.equal(quota.used, count)
  const saved = db.prepare('SELECT count(outcome) AS n FROM zembed_net_hops').get().n
  assert.equal(saved, count)
  return { fresh, replay, quota, saved, bodyBytes: expected.length }
}

try {
  for (const name of Object.keys(workloads)) {
    for (let round = 0; round < rounds; round++) {
      const order = round % 2 ? ['current', 'prior'] : ['prior', 'current']
      for (const [position, variant] of order.entries()) {
        const sdkSha256 = hashes[variant]
        using scratch = fs.mkdtempDisposableSync(`${dir.path}/batch-`)
        const metrics = await batch(clients[variant], { name, path: `${scratch.path}/net.db` })
        const row = { name, round, position, variant, sdkSha256, wasmSha256, ...metrics }
        if (vary) row.vary = true
        process.stdout.write(`${JSON.stringify(row)}\n`)
      }
    }
  }
} finally {
  await server.close()
}
