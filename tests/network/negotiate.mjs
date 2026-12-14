/** @module Compare Nano with independent Git v0 clients over scoped SDK requests. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as util from 'node:util'
import { repository } from '../../bench/network/fixture.mjs'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const exec = util.promisify(child.execFile)
const url = 'https://local.test/repo.git'
const steps = [
  ['upload-pack', 'ls-remote'], ['upload-pack'],
  ['receive-pack', 'ls-remote', '--receive-pack'], ['receive-pack'],
]
using dir = fs.mkdtempDisposableSync('zig-out/negotiate-')
const [nano, sdk] = ['nano', 'sdk'].map(name => {
  const path = `${dir.path}/${name}`
  fs.mkdirSync(path)
  return repository(path)
})
const { commit } = nano
assert.equal(sdk.commit, commit)
const calls = []

async function listen(handler) {
  const server = http.createServer(handler)
  server.listen(0, '127.0.0.1')
  await events.once(server, 'listening', { signal: AbortSignal.timeout(5000) })
  return server
}

async function read(req, index) {
  const [command, discovery] = steps[index]
  const service = `git-${command}`
  const path = discovery ? `info/refs?service=${service}` : service
  assert.equal(req.url, `/repo.git/${path}`)
  assert.equal(req.method, discovery ? 'GET' : 'POST')
  for (const field of ['authorization', 'cookie', 'proxy-authorization']) {
    assert.equal(req.headers[field], undefined)
  }
  if (!discovery) {
    assert.equal(req.headers['content-type'], `application/x-${service}-request`)
    assert.equal(req.headers.accept, `application/x-${service}-result`)
  }
  const chunks = []
  let size = 0
  for await (const chunk of req) {
    size += chunk.length
    assert.ok(size <= 65536)
    chunks.push(chunk)
  }
  if (discovery) assert.equal(size, 0)
  return Buffer.concat(chunks)
}

await using backend = await listen(async (req, res) => {
  const remote = calls.length < steps.length ? nano : sdk
  const index = calls.length % steps.length
  const [command, discovery] = steps[index]
  const input = await read(req, index)
  const service = `git-${command}`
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
const port = backend.address().port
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

async function negotiate(work) {
  const path = `${dir.path}/git.db`
  using journal = Net.sqlite({ path, owner: 'git', create: work === 'first' ? 8 : undefined })
  await using os = await Os.create({
    host: {
      ...journal, binding, fetch: dispatch, methods: ['GET', 'POST'],
      module: new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm')),
    },
    permissions: { net: ['local.test'] },
  })
  let count = 0
  await using proxy = await listen(async (req, res) => {
    const index = count++
    const stdin = await read(req, index)
    const [command, ...discovery] = steps[index]
    const argv = ['git', ...(discovery.length ? discovery : [command]), url]
    const reply = await os.net.request({ argv, id: String(index), stdin })
    assert.equal(reply.status, 200)
    assert.equal(reply.url, `https://local.test${req.url}`)
    res.writeHead(reply.status, Object.fromEntries(reply.headers)).end(reply.body)
  })
  const git = async (...args) => (await exec('git', ['-c', 'protocol.version=0', ...args], {
    cwd: dir.path, timeout: 15000,
    env: {
      HOME: fs.realpathSync(dir.path),
      PATH: process.env.PATH, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1',
      GIT_TERMINAL_PROMPT: '0', GIT_ALLOW_PROTOCOL: 'http', LC_ALL: 'C',
    },
  })).stdout
  const origin = `http://127.0.0.1:${proxy.address().port}/repo.git`
  await git('clone', '--template=', '-q', origin, work)
  assert.equal(await git('-C', work, 'rev-parse', 'HEAD'), `${commit}\n`)
  assert.deepEqual(fs.readFileSync(`${dir.path}/${work}/data`),
    sdk.run(['-C', 'repo.git', 'show', 'main:data']))
  await git('-C', work, 'push', '-q', 'origin', 'main:copy')
  assert.equal(calls.length, 2 * steps.length, `unexpected backend sends during ${work}`)
  assert.equal(count, steps.length)
}

// Clients choose different capabilities and pack encodings. Compare their wants and ref updates.
function check(remote, batch) {
  assert.equal(batch.length, steps.length)
  const [, upload, , push] = batch
  assert.ok(upload.input.toString().slice(4).startsWith(`want ${commit}`))
  assert.ok(upload.input.toString().endsWith('0009done\n'))
  assert.ok(upload.output.includes('PACK'))
  const update = `${'0'.repeat(40)} ${commit} refs/heads/copy`
  assert.equal(push.input.toString().slice(4).split('\0')[0], update)
  assert.ok(push.output.includes('ok refs/heads/copy\n'))
  const refs = remote.run(['-C', 'repo.git', 'show-ref']).toString()
  assert.equal(refs,
    `${commit} refs/heads/copy\n${commit} refs/heads/main\n${commit} refs/tags/v1\n`)
}

const { stdout } = await exec('.zig-cache/network/release/reference',
  [String(port), 'remote', '1'], { env: { LC_ALL: 'C' }, timeout: 15000 })
assert.equal(stdout, `${commit}\n`)
check(nano, calls.slice())
await negotiate('first')
check(sdk, calls.slice(steps.length))
await negotiate('reopen')
process.stdout.write(`Nano and Git: main:copy at ${commit}, 4 hops each, 0 resends.\n`)
