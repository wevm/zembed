/** @module Compare scoped Git discovery and replay with and without a competing writer. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import { fixture } from './fixture.mjs'

const cache = '.zig-cache/network'
const module = new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm'))
using dir = fs.mkdtempDisposableSync(`${cache}/ledger-`)
const server = await fixture(dir.path)
const binding = `http://127.0.0.1:${server.port}`
const argv = ['git', 'ls-remote', '--heads', 'https://local.test/repo.git']
const count = 50
const repeats = 20

async function dispatch(hop) {
  const url = new URL(hop.url)
  assert.equal(url.origin, 'https://local.test')
  assert.equal(hop.method, 'GET')
  const result = await new Promise((resolve, reject) => {
    http.get(binding + url.pathname + url.search, {
      headers: { ...Object.fromEntries(hop.headers), host: url.host },
      agent: false, signal: hop.signal,
    }, resolve).on('error', reject)
  })
  assert.ok(Number(result.headers['content-length']) <= hop.maxResponseBytes)
  return {
    status: result.statusCode, protocol: 'HTTP/1.1', reason: result.statusMessage,
    headers: Object.entries(result.headers), body: Buffer.concat(await result.toArray()),
  }
}

async function batch(sdk, options) {
  const { variant, round } = options
  const path = `${dir.path}/${variant}-${round}.db`
  using journal = sdk.Net.sqlite({ owner: 'bench', create: count, path })
  let claim = 0
  let finish = 0
  await using os = await sdk.Os.create({
    host: {
      binding, fetch: dispatch, module, methods: ['GET'],
      async claim(effect) {
        const start = performance.now()
        const value = await journal.claim(effect)
        claim += performance.now() - start
        return value
      },
      async finish(effect, outcome) {
        const start = performance.now()
        await journal.finish(effect, outcome)
        finish += performance.now() - start
      },
    },
    limits: { networkRequests: count }, permissions: { net: ['local.test'] },
  })
  const scope = os.scope({ permissions: { net: ['local.test'] } })
  const request = i => scope.net.request({ id: String(i % count), argv })
  const start = performance.now()
  const replies = []
  for (let i = 0; i < count; i++) replies.push(await request(i))
  const fresh = performance.now() - start
  const freshClaim = claim
  const body = server.check('git', count, Buffer.concat(replies.map(reply => {
    assert.equal(reply.status, 200)
    const ref = Buffer.from(reply.body).toString().match(/([a-f0-9]{40}) refs\/heads\/main/)
    return Buffer.from(`${ref[1]}\trefs/heads/main\n`)
  })))
  for (const reply of replies) assert.ok(body.equals(reply.body))
  claim = 0
  const replayStart = performance.now()
  for (let i = 0; i < repeats * count; i++) {
    const reply = await request(i)
    assert.equal(reply.status, 200)
    assert.ok(body.equals(reply.body))
  }
  const replay = performance.now() - replayStart
  server.check('git', 0, Buffer.alloc(0))
  using writer = new sql.DatabaseSync(path)
  assert.equal(writer.prepare('SELECT used FROM zembed_net_owners').get().used, count)
  const row = { variant, round, count, repeats, fresh, freshClaim, finish, replay, replayClaim: claim }
  if (round === 0) Object.assign(row, await contend(writer, { request, body }))
  return row
}

async function contend(writer, options) {
  const { request, body } = options
  writer.exec('BEGIN IMMEDIATE; UPDATE zembed_net_hops SET outcome=NULL')
  const held = performance.now()
  try {
    assert.ok(body.equals((await request(0)).body))
    return { status: 'saved', held: performance.now() - held }
  } catch (error) {
    assert.equal(error.code, 'uncertain')
    return { status: error.code, held: performance.now() - held }
  } finally {
    writer.exec('ROLLBACK')
    server.check('git', 0, Buffer.alloc(0))
  }
}

try {
  const clients = ['prior', 'current']
  for (let round = 0; round < 60; round++) {
    for (const variant of clients) {
      const sdk = await import(`../../${cache}/${variant}.mjs`)
      const row = await batch(sdk, { variant, round })
      process.stdout.write(`${JSON.stringify(row)}\n`)
      if (!round) assert.equal(row.status, variant === 'prior' ? 'uncertain' : 'saved')
    }
    clients.reverse()
  }
} finally {
  await server.close()
}
