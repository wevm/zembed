/** @module Replay the pinned shell's clone and push packets on a second real Git remote. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as util from 'node:util'
import { repository } from '../../bench/network/fixture.mjs'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const url = 'https://local.test/repo.git'
const steps = [
  ['upload-pack', 'ls-remote'], ['upload-pack'],
  ['receive-pack', 'ls-remote', '--receive-pack'], ['receive-pack'],
]
using dir = fs.mkdtempDisposableSync('zig-out/remote-')
const remotes = ['nano', 'sdk'].map(name => {
  const path = `${dir.path}/${name}`
  fs.mkdirSync(path)
  return repository(path)
})
const calls = []
const server = http.createServer(async (req, res) => {
  const remote = remotes[Math.floor(calls.length / steps.length)]
  const [command, discovery] = steps[calls.length % steps.length]
  const service = `git-${command}`
  const path = discovery ? `info/refs?service=${service}` : service
  assert.equal(req.url, `/repo.git/${path}`)
  assert.equal(req.method, discovery ? 'GET' : 'POST')
  assert.equal(req.headers.authorization, undefined)
  assert.equal(req.headers.cookie, undefined)
  if (!discovery) {
    assert.equal(req.headers['content-type'], `application/x-${service}-request`)
    assert.equal(req.headers.accept, `application/x-${service}-result`)
  }
  const chunks = []
  for await (const chunk of req) chunks.push(chunk)
  const input = Buffer.concat(chunks)
  const prefix = `# service=${service}\n`
  const size = (prefix.length + 4).toString(16).padStart(4, '0')
  const output = discovery ? Buffer.concat([
    Buffer.from(`${size}${prefix}0000`),
    remote.run([command, '--stateless-rpc', '--advertise-refs', 'repo.git']),
  ]) : remote.run([command, '--stateless-rpc', 'repo.git'], input)
  calls.push({ input, output })
  res.writeHead(200, {
    'Connection': 'close', 'Content-Length': output.length,
    'Content-Type': `application/x-${service}-${discovery ? 'advertisement' : 'result'}`,
  }).end(output)
})

server.listen(0, '127.0.0.1')
await events.once(server, 'listening', { signal: AbortSignal.timeout(5000) })
const port = server.address().port
const binding = `http://127.0.0.1:${port}`

async function dispatch(hop) {
  const target = new URL(hop.url)
  assert.equal(target.origin, 'https://local.test')
  const reply = await fetch(binding + target.pathname + target.search, {
    method: hop.method, headers: hop.headers, body: hop.body.length ? hop.body : null,
    credentials: 'omit', redirect: 'error', signal: hop.signal,
  })
  assert.ok(Number(reply.headers.get('content-length')) <= hop.maxResponseBytes)
  return {
    body: new Uint8Array(await reply.arrayBuffer()), headers: [...reply.headers],
    protocol: 'HTTP/1.1', reason: reply.statusText, status: reply.status,
  }
}

async function replay(create) {
  using journal = Net.sqlite({ path: `${dir.path}/git.db`, owner: 'git', create })
  await using os = await Os.create({
    host: {
      ...journal, binding, fetch: dispatch, methods: ['GET', 'POST'],
      module: new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm')),
    },
    permissions: { net: ['local.test'] },
  })
  for (const [i, [command, ...discovery]] of steps.entries()) {
    const argv = ['git', ...(discovery.length ? discovery : [command]), url]
    const reply = await os.net.request({ argv, id: String(i), stdin: calls[i].input })
    assert.equal(reply.status, 200)
    assert.deepEqual(Buffer.from(reply.body), calls[i].output)
  }
  assert.deepEqual(calls.slice(4), calls.slice(0, 4))
}

try {
  const { stdout } = await util.promisify(child.execFile)('.zig-cache/network/release/reference',
    [String(port), 'remote', '1'], { env: { LC_ALL: 'C' }, timeout: 15000 })
  assert.equal(stdout, `${remotes[0].commit}\n`)
  assert.equal(calls.length, 4)
  await replay(8)
  await replay()
  for (const { run, commit } of remotes) {
    assert.equal(run(['-C', 'repo.git', 'rev-parse', 'refs/heads/copy']).toString(), `${commit}\n`)
  }
  process.stdout.write('Git: four matching exchanges, copy at main, no resends on reopen.\n')
} finally {
  server.close()
  server.closeAllConnections()
}
