/** @module Kill the owner on either side of its durable save and resume the same scoped POST. */
// Build with zig build wasm-net, then run on Node 26 from the repository root:
// node --import ./bindings/ts/scripts/resolve.ts tests/network/crash.ts
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sqlite from 'node:sqlite'
import * as v8 from 'node:v8'
import { type Net, Os } from '../../bindings/ts/src/lite/index.ts'

const url = 'https://local.test/submit'
const body = Uint8Array.of(0, 255, 10)
const receipt = Uint8Array.of(128, 13, 0, 255)

async function owner(file: string, options: { action: string; endpoint: string }) {
  const { action, endpoint } = options
  const db = new sqlite.DatabaseSync(file)
  db.exec(`PRAGMA synchronous = FULL;
    CREATE TABLE IF NOT EXISTS effects (
      id TEXT, hop INTEGER, binding TEXT, plan TEXT, outcome BLOB, PRIMARY KEY(id, hop)
    )`)
  let claimed = false
  const host: Net.Host = {
    binding: endpoint,
    async claim(effect) {
      claimed = true
      const { binding, hop, id, plan } = effect
      const insert = db.prepare('INSERT OR IGNORE INTO effects VALUES (?, ?, ?, ?, NULL)')
      if (insert.run(id, hop, binding, plan).changes) return { status: 'fresh' }
      const read = db.prepare(`SELECT outcome FROM effects WHERE id=? AND hop=?
        AND binding=? AND plan=?`)
      const saved = read.get(id, hop, binding, plan)?.outcome
      if (!(saved instanceof Uint8Array)) return { status: 'uncertain' }
      return { outcome: v8.deserialize(saved), status: 'saved' }
    },
    async fetch(hop) {
      assert.equal(hop.url, url)
      const response = await fetch(endpoint + new URL(hop.url).pathname, {
        body: new Uint8Array(hop.body), method: hop.method, redirect: 'error', signal: hop.signal,
      })
      assert.equal(Number(response.headers.get('content-length')), receipt.length)
      assert.ok(receipt.length <= hop.maxResponseBytes)
      return {
        body: new Uint8Array(await response.arrayBuffer()),
        headers: [['x-receipt', response.headers.get('x-receipt') ?? '']],
        protocol: 'HTTP/1.1', reason: response.statusText, status: response.status,
      }
    },
    async finish(effect, outcome) {
      const { binding, hop, id, plan } = effect
      const save = db.prepare(`UPDATE effects SET outcome=? WHERE id=? AND hop=?
        AND binding=? AND plan=? AND outcome IS NULL`)
      assert.equal(save.run(v8.serialize(outcome), id, hop, binding, plan).changes, 1)
      // SQLite committed the outcome. The SDK still awaits finish and cannot deliver it yet.
      if (action === 'save') process.kill(process.pid, 'SIGKILL')
    },
    methods: ['POST'],
    module: new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm')),
  }
  const os = await Os.create({ host, permissions: { net: ['local.test', 'unused.test'] } })
  try {
    const scope = os.scope({ permissions: { net: action === 'denied' ? [] : ['local.test'] } })
    const result = scope.net.request({ body, id: 'order', method: 'POST', url })
    if (action === 'denied' || action === 'uncertain') {
      await assert.rejects(result, e => e instanceof Os.HostError && e.code === action)
      assert.equal(claimed, action === 'uncertain')
    } else {
      assert.deepEqual(await result, {
        body: receipt, headers: [['x-receipt', 'accepted']], protocol: 'HTTP/1.1',
        reason: 'Created', redirects: 0, status: 201, url,
      })
      assert.equal(action, 'saved')
    }
  } finally {
    await os.close()
    db.close()
  }
}

async function scenario(cut: 'accept' | 'save') {
  const dir = fs.mkdtempSync('zig-out/crash-')
  const file = `${dir}/journal.db`
  let posts = 0
  let active: child.ChildProcess
  const server = http.createServer(async (req, res) => {
    const chunks: Buffer[] = []
    for await (const part of req) chunks.push(part)
    assert.equal(req.method, 'POST')
    assert.equal(req.url, '/submit')
    assert.deepEqual(Buffer.concat(chunks), Buffer.from(body))
    assert.equal(++posts, 1)
    if (cut === 'accept') {
      // The server holds the reply until the owner dies with a pending claim.
      assert.ok(active.kill('SIGKILL'))
      return
    }
    res.writeHead(201, { 'content-length': receipt.length, 'x-receipt': 'accepted' })
    res.end(receipt)
  })
  try {
    server.listen(0, '127.0.0.1')
    await once(server, 'listening', { signal: AbortSignal.timeout(5000) })
    const address = server.address()
    assert.ok(address && typeof address !== 'string')
    const endpoint = `http://127.0.0.1:${address.port}`
    const resumed = cut === 'accept' ? 'uncertain' : 'saved'
    for (const action of [cut, 'denied', resumed]) {
      active = child.spawn(process.execPath, [
        ...process.execArgv, import.meta.filename, file, endpoint, action,
      ], { stdio: 'inherit', timeout: 15000 })
      const exit = await once(active, 'exit')
      assert.deepEqual(exit, action === cut ? [null, 'SIGKILL'] : [0, null])
      assert.equal(posts, 1)
      const journal = new sqlite.DatabaseSync(file, { readOnly: true })
      try {
        const row = journal.prepare('SELECT outcome IS NOT NULL AS saved FROM effects').all()
        assert.deepEqual(row.map(entry => entry.saved), [Number(cut === 'save')])
      } finally {
        journal.close()
      }
    }
    process.stdout.write(`${cut}: denied without grant, ${resumed}, one POST\n`)
  } finally {
    server.close()
    server.closeAllConnections()
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

const [, , file, endpoint, action] = process.argv
if (file && endpoint && action) await owner(file, { action, endpoint })
else {
  await scenario('accept')
  await scenario('save')
}
