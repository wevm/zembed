/** @module Serve and verify sequential HTTP downloads, echoes and Git discovery batches. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as events from 'node:events'
import * as http from 'node:http'
import * as util from 'node:util'

const payload = Buffer.alloc(32768)
for (let i = 0; i < payload.length; i++) payload[i] = i & 255

/** Create a deterministic remote with a binary file, a head and a tag. */
export function repository(dir) {
  const env = {
    PATH: process.env.PATH, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_AUTHOR_NAME: 'Bench', GIT_AUTHOR_EMAIL: 'bench@local.test',
    GIT_COMMITTER_NAME: 'Bench', GIT_COMMITTER_EMAIL: 'bench@local.test',
    GIT_AUTHOR_DATE: '2000-01-01T00:00:00Z', GIT_COMMITTER_DATE: '2000-01-01T00:00:00Z',
  }
  const run = (args, input) => child.execFileSync('git', args, {
    cwd: dir, env, input, stdio: 'pipe', timeout: 5000,
  })
  const git = (...args) => run(args)
  git('init', '--quiet', '--bare', '--template=', '--object-format=sha1', '-b', 'main', 'repo.git')
  const blob = run(['-C', 'repo.git', 'hash-object', '-w', '--stdin'], payload).toString().trim()
  const tree = run(['-C', 'repo.git', 'mktree'], `100644 blob ${blob}\tdata\n`).toString().trim()
  const commit = git('-C', 'repo.git', 'commit-tree', tree, '-m', 'fixture').toString().trim()
  git('-C', 'repo.git', 'update-ref', 'refs/heads/main', commit)
  git('-C', 'repo.git', 'tag', 'v1', commit)

  // Smart HTTP prefixes the protocol v0 advertisement with the service packet and a flush.
  const advertisement = Buffer.concat([
    Buffer.from('001e# service=git-upload-pack\n0000'),
    git('upload-pack', '--stateless-rpc', '--advertise-refs', 'repo.git'),
  ])
  return { advertisement, commit, run, heads: git('-C', 'repo.git', 'ls-remote', '--heads', '.') }
}

/** Start a loopback server in a fresh scratch directory and verify each batch once. */
export async function fixture(dir) {
  const { advertisement, heads } = repository(dir)
  const records = []
  const server = http.createServer((req, res) => {
    const record = { name: 'incomplete' }
    records.push(record)
    const chunks = []
    let size = 0
    req.on('data', chunk => {
      size += chunk.length
      if (size <= payload.length) chunks.push(chunk)
    })
    req.on('end', () => {
      const body = Buffer.concat(chunks)
      const post = req.method === 'POST' && req.url === '/echo' && body.equals(payload)
      const get = req.method === 'GET' && req.url === '/data'
      const git = req.method === 'GET' && req.url === '/repo.git/info/refs?service=git-upload-pack'
      const valid = req.httpVersion === '1.1' && req.headers.host === 'local.test' &&
        req.headers.authorization === undefined &&
        req.headers['proxy-authorization'] === undefined &&
        req.headers.cookie === undefined && size === body.length &&
        (post || ((git || get) && size === 0))
      res.setHeader('Connection', 'close')
      if (!valid) {
        record.name = 'invalid'
        res.writeHead(400, { 'Content-Length': 0 }).end()
        return
      }
      record.name = post ? 'post' : 'get'
      if (git) record.name = 'git'
      const response = git ? advertisement : payload
      res.on('finish', () => { record.status = res.statusCode })
      res.writeHead(200, {
        'Content-Length': response.length,
        'Content-Type': git ? 'application/x-git-upload-pack-advertisement' :
          'application/octet-stream',
      }).end(response)
    })
  })
  server.listen(0, '127.0.0.1')
  await events.once(server, 'listening')
  return {
    port: server.address().port,
    check(name, count, stdout) {
      const batch = records.splice(0)
      assert.ok(['git', 'raw', 'post', 'get'].includes(name))
      assert.equal(batch.length, count)
      for (const record of batch) {
        assert.equal(record.name, name === 'raw' ? 'git' : name)
        assert.equal(record.status, 200)
      }
      const expected = { git: heads, raw: advertisement, post: payload, get: payload }[name]
      assert.ok(Buffer.isBuffer(stdout))
      assert.equal(stdout.length, count * expected.length)
      for (let i = 0; i < stdout.length; i += expected.length) {
        assert.ok(stdout.subarray(i, i + expected.length).equals(expected))
      }
      return name === 'git' ? advertisement : expected
    },
    close: util.promisify(server.close.bind(server)),
  }
}
