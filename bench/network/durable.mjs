/** @module Measure scoped SQLite network claims, finishes and saved replies on loopback. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import * as util from 'node:util'
import * as threads from 'node:worker_threads'
import * as current from '../../.zig-cache/network/current.mjs'
import * as prior from '../../.zig-cache/network/prior.mjs'
import { fixture } from './fixture.mjs'

const rounds = Number(process.argv[2] ?? 12)
assert.ok(Number.isInteger(rounds) && rounds >= 2 && rounds <= 100 && rounds % 2 === 0)
const vary = process.argv[3] === 'vary'
const compete = process.argv[4] === 'nano'
const isolated = process.argv[5] === 'isolated'
const cache = '.zig-cache/network'
const count = 50
const native = `${cache}/durable/release/nano`
const orders = [
  ['prior', 'current', 'nano'], ['nano', 'current', 'prior'],
  ['current', 'nano', 'prior'], ['prior', 'nano', 'current'],
  ['nano', 'prior', 'current'], ['current', 'prior', 'nano'],
]
if (compete) assert.equal(rounds % orders.length, 0)
const clients = { prior, current }
const images = Object.fromEntries(Object.keys(clients).map(variant => {
  const image = fs.readFileSync(compete && variant === 'prior'
    ? `${cache}/prior.wasm` : 'zig-out/bin/zembed-net.wasm')
  return [variant, { module: new WebAssembly.Module(image), sha: crypto.hash('sha256', image) }]
}))
const hashes = Object.fromEntries(Object.keys(clients).map(variant => [
  variant, crypto.hash('sha256', fs.readFileSync(`${cache}/${variant}.mjs`)),
]))
if (hashes.prior === hashes.current) process.stderr.write('Both SDK bundles are identical.\n')
if (compete) hashes.nano = crypto.hash('sha256', fs.readFileSync(native))
const workloads = {
  git: { argv: ['git', 'ls-remote', '--heads', 'https://local.test/repo.git'] },
  post: {
    argv: ['curl', '-s', '--data-binary', '@-', 'https://local.test/echo'],
    stdin: Uint8Array.from({ length: 32768 }, (_, i) => i),
  },
}
const worker = threads.parentPort
using dir = worker ? null : fs.mkdtempDisposableSync(`${cache}/durable-`)
const server = worker ? threads.workerData : await fixture(dir.path)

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
  if (worker) {
    if (sends) worker.postMessage(Buffer.concat(output))
  } else server.check(name, sends, Buffer.concat(output))
  assert.equal(times.claims, size)
  assert.equal(times.finishes, sends)
  const p95Ms = samples.toSorted((a, b) => a - b)[Math.ceil(size * 0.95) - 1]
  return { size, sends, batchMs, p95Ms, ...times, samplesMs: sends ? samples : undefined }
}

async function batch(sdk, options) {
  const { name, path, module } = options
  const expected = worker ? Buffer.from(options.expected) : server.check(name, 0, Buffer.alloc(0))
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
  return { fresh, replay, expected }
}

async function competitor(name, path) {
  const args = [String(server.port), name, path]
  if (vary) args.push('vary')
  const { stdout, stderr } = await util.promisify(child.execFile)(native, args, {
    encoding: 'buffer', env: { LC_ALL: 'C' }, timeout: 30000, maxBuffer: 12 << 20,
  })
  const output = stdout.subarray(0, stdout.length / 6)
  const expected = server.check(name, count, output)
  assert.equal(output.length * 6, stdout.length)
  for (let i = 1; i < 6; i++) {
    assert.ok(output.equals(stdout.subarray(i * output.length, (i + 1) * output.length)))
  }
  return { ...JSON.parse(stderr.toString()), expected }
}

function verify(path, result) {
  const { fresh, replay, expected } = result
  assert.equal(fresh.samplesMs.length, count)
  using db = new sql.DatabaseSync(path, { readOnly: true })
  assert.equal(db.prepare('PRAGMA journal_mode').get().journal_mode, 'wal')
  const quota = db.prepare('SELECT ceiling, used FROM zembed_net_owners').get()
  assert.equal(quota.ceiling, count)
  assert.equal(quota.used, count)
  const rows = db.prepare(`SELECT CAST(id AS TEXT) AS id, hop, CAST(plan AS TEXT) AS plan,
    CAST(outcome AS TEXT) AS outcome FROM zembed_net_hops`).all()
  assert.equal(rows.length, count)
  const body = expected.toString('hex')
  for (const row of rows) {
    assert.equal(row.hop, 0)
    const plan = JSON.parse(row.plan)
    assert.equal(plan.maxResponseBytes, vary ? 65536 - Number(row.id) : 65536)
    assert.equal(plan.body, plan.method === 'GET' ? '' : body)
    const { response } = JSON.parse(row.outcome)
    assert.equal(response.status, 200)
    assert.equal(response.body, body)
  }
  return { fresh, replay, quota, saved: rows.length, bodyBytes: expected.length }
}

// Separate heaps prevent one client's collection or JIT feedback from charging the next.
async function run(client, options) {
  const { variant, name, path } = options
  if (variant === 'nano') return competitor(name, path)
  if (!client) return batch(clients[variant], { name, path, module: images[variant].module })
  const expected = server.check(name, 0, Buffer.alloc(0))
  client.postMessage({ name, path, expected })
  const signal = AbortSignal.timeout(30000)
  const [output] = await events.once(client, 'message', { signal })
  const [result] = await events.once(client, 'message', { signal })
  server.check(name, count, Buffer.from(output))
  return { ...result, expected }
}

if (worker) {
  const { variant } = server
  worker.on('message', async options => {
    const module = images[variant].module
    const { fresh, replay } = await batch(clients[variant], { ...options, module })
    worker.postMessage({ fresh, replay })
  })
} else await main()

async function main() {
  const pool = {}
  if (isolated) {
    for (const variant of Object.keys(clients)) {
      pool[variant] = new threads.Worker(new URL(import.meta.url), {
        argv: process.argv.slice(2), workerData: { variant, port: server.port },
      })
    }
  }
  try {
    await compare(pool)
  } finally {
    await Promise.all(Object.values(pool).map(client => client.terminate()))
    await server.close()
  }
}

async function compare(pool) {
  for (const name of Object.keys(workloads)) {
    for (let round = 0; round < rounds; round++) {
      const paired = round % 2 ? ['current', 'prior'] : ['prior', 'current']
      const order = compete ? orders[round % orders.length] : paired
      for (const [position, variant] of order.entries()) {
        const sdkSha256 = hashes[variant]
        const wasmSha256 = images[variant]?.sha
        using scratch = fs.mkdtempDisposableSync(`${dir.path}/batch-`)
        const path = `${scratch.path}/net.db`
        const result = await run(pool[variant], { variant, name, path })
        const metrics = verify(path, result)
        const row = { name, round, position, variant, sdkSha256, wasmSha256, ...metrics }
        if (isolated) row.isolated = true
        if (vary) row.vary = true
        process.stdout.write(`${JSON.stringify(row)}\n`)
      }
    }
  }
}
