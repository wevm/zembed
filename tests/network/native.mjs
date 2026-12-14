/** @module Compare live native SDK hops and reopen each SQLite journal in the other hosts. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import * as util from 'node:util'
import { repository } from '../../bench/network/fixture.mjs'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

using dir = fs.mkdtempDisposableSync('zig-out/native-')
const database = `${dir.path}/journal.db`
child.execFileSync('zig-out/bin/network-sqlite', [database], { stdio: 'inherit' })
child.execFileSync(process.execPath, [...process.execArgv, 'tests/network/reopen.ts', database], {
  stdio: 'inherit', timeout: 15000,
})
const { advertisement, commit, run } = repository(dir.path)
const payload = Buffer.from(Array.from({ length: 32768 }, (_, i) => i & 255))
const origin = 'https://local.test'
const url = `${origin}/repo.git`
const packet = line => (line.length + 4).toString(16).padStart(4, '0') + line + '0000'
const want = Buffer.from(packet(`want ${commit}\n`) + '0009done\n')
const update = packet(`${'0'.repeat(40)} ${commit} refs/heads/copy\0report-status\n`)
const calls = []
let sink
const server = http.createServer(async (req, res) => {
  const chunks = []
  for await (const chunk of req) chunks.push(chunk)
  const input = Buffer.concat(chunks)
  assert.equal(req.headers.host, 'local.test')
  assert.equal(req.headers.authorization, undefined)
  assert.equal(req.headers['proxy-authorization'], undefined)
  assert.equal(req.headers.cookie, undefined)
  assert.equal(Number(req.headers['content-length']), input.length)
  const echo = req.url === '/echo'
  const discovery = req.url === '/repo.git/info/refs?service=git-upload-pack'
  assert.equal(req.method, discovery ? 'GET' : 'POST')
  let output = input
  let type = 'application/octet-stream'
  if (echo) {
    assert.deepEqual(input, payload)
  } else if (discovery) {
    assert.equal(input.length, 0)
    output = advertisement
    type = 'application/x-git-upload-pack-advertisement'
  } else {
    const upload = req.url === '/repo.git/git-upload-pack'
    const command = upload ? 'upload-pack' : 'receive-pack'
    if (!upload) assert.equal(req.url, '/sink/git-receive-pack')
    type = `application/x-git-${command}-result`
    assert.equal(req.headers['content-type'], `application/x-git-${command}-request`)
    output = run([command, '--stateless-rpc', upload ? 'repo.git' : sink], input)
  }
  if (!echo) assert.equal(req.headers.accept, type)
  calls.push({ method: req.method, path: req.url, headers: req.headers, input, output, type })
  res.sendDate = false
  res.writeHead(200, {
    'Connection': 'close', 'Content-Length': output.length, 'Content-Type': type,
  }).end(output)
})
server.listen(0, '127.0.0.1')
await events.once(server, 'listening', { signal: AbortSignal.timeout(5000) })
const binding = String(server.address().port)

async function native(binary, options) {
  const { path, mode, id, argv, stdin } = options
  const args = [binding, path, mode, id, ...argv]
  const host = binary === 'zig' ? 'zig-out/bin/network-native' : 'target/debug/examples/network_native'
  const work = util.promisify(child.execFile)(host, args, {
    encoding: 'buffer', env: { LC_ALL: 'C' }, timeout: 15000,
  })
  work.child.stdin.end(stdin)
  const { stdout, stderr } = await work
  assert.equal(stderr.length, 0, stderr.toString())
  return stdout
}

async function compare(writer, reader) {
  sink = `${writer}.git`
  run(['init', '--bare', '-q', '--template=', '--object-format=sha1', sink])
  const path = `${dir.path}/${writer}.db`
  const start = calls.length
  const commands = []
  async function live(argv, stdin = Buffer.alloc(0)) {
    const id = String(commands.length)
    const request = { argv, id, stdin }
    const mode = commands.length === 0 ? 'create' : 'send'
    const body = await native(writer, { ...request, path, mode })
    commands.push(request)
    assert.equal(calls.length, start + commands.length)
    assert.deepEqual(calls.at(-1).input, stdin)
    assert.deepEqual(body, calls.at(-1).output)
    return body
  }

  await live(['curl', '-s', '--data-binary', '@-', `${origin}/echo`], payload)
  await live(['git', 'ls-remote', '--heads', url])
  const reply = await live(['git', 'upload-pack', url], want)
  assert.equal(reply.toString('ascii', 0, 12), '0008NAK\nPACK')
  const push = Buffer.concat([Buffer.from(update), reply.subarray(8)])
  const result = await live(['git', 'receive-pack', `${origin}/sink`], push)
  assert.ok(result.includes('ok refs/heads/copy\n'))
  assert.equal(run(['-C', sink, 'rev-parse', 'refs/heads/copy']).toString(), `${commit}\n`)
  assert.deepEqual(run(['-C', sink, 'cat-file', 'blob', 'copy:data']), payload)

  // Readers must reopen the last committed snapshot without waiting for this writer.
  using lock = new sql.DatabaseSync(path)
  lock.exec('BEGIN IMMEDIATE; UPDATE zembed_net_hops SET outcome=NULL')
  assert.equal(lock.prepare('SELECT changes() AS n').get().n, commands.length)
  using journal = Net.sqlite({ owner: 'native', path })
  await using os = await Os.create({
    host: {
      ...journal, binding, methods: ['GET', 'POST'],
      async fetch() { throw new Error('Unexpected replay dispatch.') },
    },
    permissions: { net: ['local.test'] },
  })
  for (const [i, request] of commands.entries()) {
    const { output, type } = calls[start + i]
    const body = await native(reader, { ...request, path, mode: 'replay' })
    assert.deepEqual(body, output)
    const saved = await os.net.request(request)
    assert.equal(saved.status, 200)
    assert.deepEqual(saved.headers, [
      ['Connection', 'close'], ['Content-Length', String(output.length)], ['Content-Type', type],
    ])
    assert.deepEqual(Buffer.from(saved.body), output)
  }
  lock.exec('ROLLBACK')
  assert.equal(lock.prepare('SELECT used FROM zembed_net_owners').get().used, commands.length)
  assert.equal(calls.length, start + commands.length)
}

try {
  await compare('zig', 'rust')
  await compare('rust', 'zig')
  assert.deepEqual(calls.slice(4), calls.slice(0, 4))
  process.stdout.write(`Zig and Rust: 32768-byte POST, Git discovery, upload and push ${commit}.\n`)
  process.stdout.write('Eight live sends, sixteen native and Wasm replays, zero resends.\n')
} finally {
  server.close()
  server.closeAllConnections()
}
