/** @module Check utility hops, byte budgets and SQLite recovery over loopback HTTP. */
// Run after zig build wasm-net and python3 bench/network/build.py with Node 26:
// node --import ./bindings/ts/scripts/resolve.ts tests/network/hops.ts
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import * as util from 'node:util'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const origin = 'https://local.test'
const binary = Uint8Array.of(0, 255, 10, 128)
const module = new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm'))
using dir = fs.mkdtempDisposableSync('zig-out/hops-')
const options = { owner: 'tenant', path: `${dir.path}/journal.db` }
const received: string[] = []
const server = http.createServer(async (req, res) => {
  const chunks: Buffer[] = []
  for await (const chunk of req) chunks.push(chunk)
  received.push(`${req.method} ${req.url}`)
  assert.deepEqual(Buffer.concat(chunks), Buffer.from(req.method === 'PUT' ? binary : []))
  assert.equal(req.headers['x-test'], req.url === '/get' ? 'wget' : undefined)
  // Hold the request open until the exchange deadline aborts the socket.
  if (req.url === '/slow') return
  if (req.url === '/start') {
    res.writeHead(307, { 'content-length': 2, location: '/end' })
    return res.end('go')
  }
  res.sendDate = false
  res.writeHead(200, {
    'content-length': binary.length,
    'content-type': 'application/octet-stream',
    connection: 'close',
  })
  res.end(binary)
})

async function dispatch(hop: Net.Hop): Promise<Net.Reply> {
  const url = new URL(hop.url)
  assert.equal(url.origin, origin)
  assert.equal(hop.url, origin + url.pathname)
  const reply = await fetch(endpoint + url.pathname, {
    body: hop.body.length ? new Uint8Array(hop.body) : null,
    credentials: 'omit', headers: hop.headers.map<[string, string]>(pair => [...pair]),
    method: hop.method, redirect: 'manual', signal: hop.signal,
  })
  if (hop.method !== 'HEAD' && Number(reply.headers.get('content-length')) > hop.maxResponseBytes) {
    await reply.body?.cancel()
    throw new Os.HostError('limit')
  }
  return {
    body: new Uint8Array(await reply.arrayBuffer()),
    headers: [...reply.headers],
    protocol: 'HTTP/1.1', reason: reply.statusText, status: reply.status,
  }
}

function inspect() {
  using db = new sql.DatabaseSync(options.path, { readOnly: true })
  assert.equal(db.prepare('SELECT used FROM zembed_net_owners').get()?.used, 8)
  const rows = db.prepare(`SELECT CAST(id AS TEXT) AS id, hop,
    json_extract(CAST(plan AS TEXT), '$.maxResponseBytes') AS budget,
    coalesce(json_extract(CAST(outcome AS TEXT), '$.response.status'),
             json_extract(CAST(outcome AS TEXT), '$.error')) AS result
    FROM zembed_net_hops ORDER BY id, hop`).all()
  assert.deepEqual(rows.map(row => [row.id, row.hop, row.budget, row.result]), [
    ['exact', 0, 6, 307], ['exact', 1, 4, 200],
    ['head', 0, 0, 200], ['request', 0, 6, 307],
    ['response', 0, 5, 307], ['response', 1, 3, 'limit'],
    ['slow', 0, 4, null], ['wget', 0, 4, 200],
  ])
}

async function run(reopen: boolean) {
  using journal = Net.sqlite(reopen ? options : { ...options, create: 10 })
  await using os = await Os.create({
    host: {
      ...journal, binding: endpoint, fetch: dispatch, methods: ['GET', 'HEAD', 'PUT'], module,
    },
    permissions: { net: ['local.test'] },
  })
  const ok = {
    body: binary,
    headers: [
      ['connection', 'close'],
      ['content-length', '4'],
      ['content-type', 'application/octet-stream'],
    ],
    protocol: 'HTTP/1.1', reason: 'OK', redirects: 0, status: 200,
  }
  assert.deepEqual(await os.net.request({
    argv: ['curl', '-I', `${origin}/head`], id: 'head', maxResponseBytes: 0,
  }), { ...ok, body: new Uint8Array(), url: `${origin}/head` })
  assert.deepEqual(await os.net.request({
    argv: ['wget', '--header=X-Test: wget', `${origin}/get`], id: 'wget', maxResponseBytes: 4,
  }), { ...ok, url: `${origin}/get` })
  // Two four-byte uploads and a two-byte redirect before the four-byte reply.
  const put = {
    argv: ['curl', '-L', '-T', '-', `${origin}/start`], id: 'exact',
    maxRequestBytes: 8, maxResponseBytes: 6, stdin: binary,
  }
  assert.deepEqual(await os.net.request(put), { ...ok, redirects: 1, url: `${origin}/end` })
  const limit = { code: 'limit' }
  await assert.rejects(os.net.request({ ...put, id: 'request', maxRequestBytes: 7 }), limit)
  await assert.rejects(os.net.request({ ...put, id: 'response', maxResponseBytes: 5 }), limit)
  await assert.rejects(os.net.request({
    id: 'slow', maxResponseBytes: 4, method: 'GET', timeoutMs: 500, url: `${origin}/slow`,
  }), { code: reopen ? 'uncertain' : 'timeout' })
}

server.listen(0, '127.0.0.1')
await events.once(server, 'listening', { signal: AbortSignal.timeout(5000) })
const address = server.address()
assert.ok(address && typeof address !== 'string')
const endpoint = `http://127.0.0.1:${address.port}`
try {
  const { stdout } = await util.promisify(child.execFile)(
    '.zig-cache/network/release/reference', [String(address.port), 'http', '1'],
    { encoding: 'buffer', env: { LC_ALL: 'C' }, timeout: 15000 },
  )
  assert.deepEqual(received.splice(0), ['HEAD /head', 'GET /get', 'PUT /end'])
  // The shell prints HEAD fields. The SDK returns its status and empty body separately.
  assert.deepEqual(stdout, Buffer.concat([
    Buffer.from('HTTP/1.1 200 OK\r\ncontent-length: 4\r\n' +
      'content-type: application/octet-stream\r\nconnection: close\r\n\r\n'), binary, binary,
  ]))
  for (const reopen of [false, true]) {
    await run(reopen)
    inspect()
    assert.deepEqual(received, [
      'HEAD /head', 'GET /get', 'PUT /start', 'PUT /end', 'PUT /start',
      'PUT /start', 'PUT /end', 'GET /slow',
    ])
  }
  process.stdout.write('HEAD, wget, PUT 307, byte limits, timeout: 8 hops, no resends on reopen.\n')
} finally {
  server.close()
  server.closeAllConnections()
}
