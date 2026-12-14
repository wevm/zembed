/** @module Cancel accepted HTTPS and Git writes without repeating them after a restart. */
// Build with zig build wasm-net, then run on Node 26 with Git and OpenSSL:
// node --import ./bindings/ts/scripts/resolve.ts tests/network/cancel.ts
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as fs from 'node:fs'
import type { IncomingMessage, ServerResponse } from 'node:http'
import * as https from 'node:https'
import * as sql from 'node:sqlite'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const module = new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm'))
const binary = Buffer.from([0, 255, 10, 128])
const origin = 'https://local.test'
// Keep the ephemeral TLS key in memory and trust only this certificate on the loopback client.
const pem = child.execFileSync('openssl', [
  'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes',
  '-keyout', '-', '-subj', '/CN=local.test', '-addext', 'subjectAltName=DNS:local.test',
  '-days', '1',
], { stdio: 'pipe', timeout: 5000 })
const cert = pem.subarray(pem.indexOf('-----BEGIN CERTIFICATE-----'))

function push(cwd: string) {
  function git(args: readonly string[], input?: Buffer | string) {
    return child.execFileSync('git', args, {
      cwd, env: { GIT_CONFIG_NOSYSTEM: '1', HOME: cwd, PATH: process.env.PATH },
      input, timeout: 5000,
    })
  }
  git(['init', '--bare', '-q', 'source'])
  git(['init', '--bare', '-q', 'sink'])
  const oid = git(['-C', 'source', 'hash-object', '-w', '--stdin'], binary).toString().trim()
  const pack = git(['-C', 'source', 'pack-objects', '--stdout'], `${oid}\n`)
  const command = `${'0'.repeat(40)} ${oid} refs/tags/pushed\0report-status\n`
  const length = (4 + command.length).toString(16).padStart(4, '0')
  return {
    accept(body: Buffer) {
      const status = git(['receive-pack', '--stateless-rpc', 'sink'], body)
      assert.ok(status.includes('ok refs/tags/pushed\n'))
      assert.deepEqual(git(['-C', 'sink', 'cat-file', 'blob', 'refs/tags/pushed']), binary)
    },
    stdin: Buffer.concat([Buffer.from(`${length}${command}0000`), pack]),
  }
}

function inspect(path: string, id: string) {
  using db = new sql.DatabaseSync(path, { readOnly: true })
  const owners = db.prepare('SELECT ceiling, used FROM zembed_net_owners').all()
  assert.deepEqual(owners.map(row => [row.ceiling, row.used]), [[2, 1]])
  const rows = db.prepare('SELECT CAST(id AS TEXT) AS id, hop, outcome FROM zembed_net_hops').all()
  assert.deepEqual(rows.map(row => [row.id, row.hop, row.outcome]), [[id, 0, null]])
}

async function scenario(id: 'https' | 'git_remote') {
  using dir = fs.mkdtempDisposableSync('zig-out/cancel-')
  const options = { owner: 'tenant', path: `${dir.path}/journal.db` }
  const remote = id === 'git_remote' ? push(dir.path) : undefined
  const path = remote ? '/sink/git-receive-pack' : '/submit'
  const input: Net.Request = remote
    ? { argv: ['git', 'receive-pack', `${origin}/sink`], id, stdin: remote.stdin }
    : { body: binary, id, method: 'POST', url: origin + path }
  const controller = new AbortController()
  const signal = AbortSignal.timeout(5000)
  const server = https.createServer({ cert, key: pem })
  let sends = 0
  let aborted = false
  try {
    server.listen(0, '127.0.0.1')
    await once(server, 'listening', { signal })
    const address = server.address()
    assert.ok(address && typeof address !== 'string')
    const { port } = address
    async function fetch(hop: Net.Hop): Promise<never> {
      sends++
      assert.equal(hop.url, origin + path)
      const request = https.request({
        agent: false, ca: cert, headers: ['Host', 'local.test', ...hop.headers.flat()],
        hostname: '127.0.0.1', method: hop.method, path, port, servername: 'local.test',
        signal: hop.signal,
      })
      request.once('error', error => { aborted = error.name === 'AbortError' })
      const reply = once(request, 'response', { signal })
      request.end(hop.body)
      await reply
      throw new Error('The server must withhold the reply.')
    }
    const open = (journal: Net.Journal) => Os.create({
      host: { ...journal, binding: `local.test:${port}`, fetch, methods: ['POST'], module },
      limits: { networkRequests: 2 }, permissions: { net: ['local.test'] },
    })
    {
      using journal = Net.sqlite({ ...options, create: 2 })
      await using os = await open(journal)
      const accepted = cancel(server, { controller, path, remote, signal })
      const pending = os.net.request({ ...input, signal: controller.signal })
      await Promise.all([
        assert.rejects(pending, e => e instanceof Os.HostError && e.code === 'cancelled'),
        accepted,
      ])
      assert.ok(aborted)
    }
    inspect(options.path, id)
    {
      using journal = Net.sqlite(options)
      await using os = await open(journal)
      await assert.rejects(os.net.request(input), { code: 'uncertain' })
    }
    inspect(options.path, id)
    assert.equal(sends, 1)
    process.stdout.write(`${id}: cancelled, socket closed, reopened uncertain, 1 POST, used 1/2\n`)
  } finally {
    server.close()
    server.closeAllConnections()
  }
}

async function cancel(server: https.Server, options: {
  controller: AbortController
  path: string
  remote: ReturnType<typeof push> | undefined
  signal: AbortSignal
}) {
  const { controller, path, remote, signal } = options
  const [request, response] = await once(server, 'request', { signal }) as [
    IncomingMessage, ServerResponse,
  ]
  assert.equal(request.method, 'POST')
  assert.equal(request.url, path)
  if (remote)
    assert.equal(request.headers['content-type'], 'application/x-git-receive-pack-request')
  const expected = remote?.stdin ?? binary
  const body = Buffer.alloc(expected.length)
  let length = 0
  request.setTimeout(5000, () => request.destroy())
  for await (const chunk of request) {
    assert.ok(length + chunk.length <= body.length)
    length += chunk.copy(body, length)
  }
  assert.equal(length, expected.length)
  assert.deepEqual(body, expected)
  remote?.accept(body)
  // A cancelled promise alone does not establish that the client stopped the real transport.
  const closed = once(request.socket, 'close', { signal })
  controller.abort()
  await closed
  assert.equal(response.writableEnded, false)
}

await scenario('https')
await scenario('git_remote')
