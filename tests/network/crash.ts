/** @module Resume scoped POSTs across process loss, dropped replies and competing owners. */
// Build with zig build wasm-net, then run on Node 26 from the repository root:
// node --import ./bindings/ts/scripts/resolve.ts tests/network/crash.ts
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as fs from 'node:fs'
import * as http from 'node:http'
import * as sql from 'node:sqlite'
import { type Net, Os } from '../../bindings/ts/src/lite/index.ts'
import { sqlite } from '../../bindings/ts/src/Net.ts'

const url = 'https://local.test/submit'
const body = Uint8Array.of(0, 255, 10)
const receipt = Uint8Array.of(128, 13, 0, 255)

async function owner(file: string, options: { action: string; endpoint: string; id: string }) {
  const { action, endpoint, id } = options
  // A concurrent writer must not hide a receipt that survived SIGKILL.
  using writer = action === 'saved' ? new sql.DatabaseSync(file) : null
  writer?.exec('BEGIN IMMEDIATE; UPDATE zembed_net_hops SET outcome=NULL')
  const journal = sqlite({ path: file, owner: 'tenant' })
  let status: string | undefined
  const host: Net.Host = {
    ...journal,
    binding: action === 'binding' ? endpoint + '/other' : endpoint,
    async claim(effect) {
      if (action === 'race') {
        const start = once(process, 'message')
        process.send!('ready')
        await start
        process.disconnect()
      }
      const claim = await journal.claim(effect)
      status = claim.status
      if (action === 'claim' && claim.status === 'fresh') process.kill(process.pid, 'SIGKILL')
      return claim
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
      await journal.finish(effect, outcome)
      // SQLite committed the outcome. The SDK still awaits finish and cannot deliver it yet.
      if (action === 'save') process.kill(process.pid, 'SIGKILL')
    },
    methods: ['POST'],
    module: new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm')),
  }
  const os = await Os.create({
    host,
    limits: { networkRequests: action === 'limit' ? 1024 : 1 },
    permissions: { net: ['local.test', 'unused.test'] },
  })
  try {
    const net = action === 'denied' ? ['unused.test'] : ['local.test']
    const scope = os.scope({ permissions: { net } })
    const result = scope.net.request({
      body: action === 'plan' ? Uint8Array.of(0, 255, 11) : body, id, method: 'POST', url,
    })
    await verify(result, action)
    if (action === 'denied') assert.equal(status, undefined)
    if (action === 'uncertain') assert.equal(status, 'uncertain')
    if (action === 'saved' || action === 'transport') assert.equal(status, 'saved')
  } finally {
    await os.close()
    journal.close()
  }
}

async function verify(result: Promise<Net.Response>, action: string) {
  if (action !== 'saved' && action !== 'race') {
    const codes: Record<string, string> = {
      binding: 'conflict', lost: 'transport', plan: 'conflict',
    }
    const code = codes[action] ?? action
    await assert.rejects(result, e => e instanceof Os.HostError && e.code === code)
    return
  }
  try {
    assert.deepEqual(await result, {
      body: receipt, headers: [['x-receipt', 'accepted']], protocol: 'HTTP/1.1',
      reason: 'Created', redirects: 0, status: 201, url,
    })
  } catch (error) {
    if (action !== 'race' || !(error instanceof Os.HostError) || error.code !== 'limit') throw error
    process.exitCode = 2
  }
}

function inspect(file: string, options: { id: string; saved: boolean }) {
  const db = new sql.DatabaseSync(file, { readOnly: true })
  try {
    const owners = db.prepare('SELECT ceiling, used FROM zembed_net_owners').all()
    assert.deepEqual(owners.map(row => [row.ceiling, row.used]), [[1, 1]])
    const hops = db.prepare(`SELECT CAST(id AS TEXT) AS id, hop, outcome IS NOT NULL AS saved
      FROM zembed_net_hops`).all()
    assert.deepEqual(hops.map(row => [row.id, row.hop, row.saved]), [
      [options.id, 0, Number(options.saved)],
    ])
  } finally {
    db.close()
  }
}

async function compete(file: string, endpoint: string) {
  const workers = ['first', 'second'].map(id => {
    const worker = child.fork(import.meta.filename, [file, endpoint, 'race', id], { timeout: 15000 })
    const ready = once(worker, 'message', { signal: AbortSignal.timeout(5000) })
    return { worker, id, ready, exit: once(worker, 'exit') }
  })
  try {
    const messages = await Promise.all(workers.map(entry => entry.ready))
    for (const message of messages) assert.equal(message[0], 'ready')
    for (const entry of workers) entry.worker.send('start')
    const exits = await Promise.all(workers.map(entry => entry.exit))
    assert.deepEqual(exits.map(exit => exit[1]), [null, null])
    const codes = exits.map(exit => exit[0])
    assert.deepEqual([...codes].sort(), [0, 2])
    return workers[codes.indexOf(0)]!.id
  } finally {
    for (const entry of workers) if (entry.worker.exitCode === null) entry.worker.kill()
  }
}

async function scenario(cut: 'claim' | 'accept' | 'save' | 'lost' | 'race') {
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
    if (cut === 'lost') return res.destroy()
    res.writeHead(201, { 'content-length': receipt.length, 'x-receipt': 'accepted' })
    res.end(receipt)
  })
  try {
    server.listen(0, '127.0.0.1')
    await once(server, 'listening', { signal: AbortSignal.timeout(5000) })
    const address = server.address()
    assert.ok(address && typeof address !== 'string')
    const endpoint = `http://127.0.0.1:${address.port}`
    sqlite({ path: file, owner: 'tenant', create: 1 }).close()
    const resumed = {
      claim: 'uncertain', accept: 'uncertain', save: 'saved', lost: 'transport', race: 'saved',
    }[cut]
    const saved = resumed !== 'uncertain'
    const id = cut === 'race' ? await compete(file, endpoint) : 'order'
    const actions = ['denied', 'binding', 'plan', 'limit', resumed]
    if (cut !== 'race') actions.unshift(cut)
    else inspect(file, { id, saved })
    for (const action of actions) {
      active = child.spawn(process.execPath, [
        ...process.execArgv, import.meta.filename, file, endpoint, action,
        action === 'limit' ? 'fresh' : id,
      ], { stdio: 'inherit', timeout: 15000 })
      const exit = await once(active, 'exit')
      assert.deepEqual(exit, action === cut && cut !== 'lost' ? [null, 'SIGKILL'] : [0, null])
      assert.equal(posts, cut === 'claim' ? 0 : 1)
      inspect(file, { id, saved })
    }
    process.stdout.write(`${cut}: ${resumed}, ${posts} POST, used 1/1\n`)
  } finally {
    server.close()
    server.closeAllConnections()
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

const [, , file, endpoint, action, id] = process.argv
if (file && endpoint && action && id) await owner(file, { action, endpoint, id })
else {
  await scenario('claim')
  await scenario('accept')
  await scenario('save')
  await scenario('lost')
  await scenario('race')
}
