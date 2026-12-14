/** Drive the HTTP planner against loopback and a real SQLite journal. @module */
import * as Child from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as System from 'node:os'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import { type Net, Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { local } from '../examples/network.js'

const url = 'https://local.test/'
const get = { id: 'read', method: 'GET', url } as const
const permissions = { net: ['local.test'] }
const bytes = Uint8Array.of(0, 255)

async function listen() {
  const paths: string[] = []
  const server = Http.createServer((request, reply) => {
    paths.push(`${request.method} ${request.url}`)
    if (request.url === '/hold') return
    if (request.url === '/drop') return reply.destroy()
    if (request.url === '/start' || request.url === '/away') {
      reply.writeHead(307, { Location: request.url === '/start' ? 'end' : '//other.test/' })
      reply.end('x')
      return
    }
    reply.sendDate = false
    if (request.url?.startsWith('/fields')) {
      const count = Number(request.url.slice(7))
      reply.writeHead(409, 'Custom', {
        'Content-Length': '2',
        Connection: 'close',
        X: Array.from({ length: count }, () => 'a'),
      })
      return reply.end(bytes)
    }
    if (request.url?.startsWith('/size')) {
      // HTTP/1.1, Custom, Content-Length2, Connectionclose and X occupy 45 bytes.
      const length = Number(request.url.slice(5)) - 45
      reply.writeHead(409, 'Custom', {
        'Content-Length': '2',
        Connection: 'close',
        X: 'é'.repeat(Math.floor(length / 2)) + 'a'.repeat(length % 2),
      })
      return reply.end(bytes)
    }
    reply.writeHead(409, 'Custom', [
      'X-Test',
      'a',
      'X-Test',
      'b',
      'Content-Length',
      '2',
      'Connection',
      'close',
    ])
    if (request.method === 'PUT') request.pipe(reply)
    else reply.end(bytes)
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('No port.')
  const { port } = address
  return {
    paths,
    port,
    server,
    async [Symbol.asyncDispose]() {
      server.closeAllConnections()
      await server[Symbol.asyncDispose]()
    },
  }
}

describe('request', () => {
  test('requires both a transport and exact hosts, and only narrows effective grants', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const host: Net.Host = { ...local(db, 1), methods: ['GET'] }
    await using none = await Lite.create({ host })
    await using missing = await Lite.create({ permissions })
    expect(none.capabilities.net).toStrictEqual({ hosts: [], methods: [] })
    await expect(none.net.request(get)).rejects.toThrow(new Os.HostError('denied'))
    await expect(missing.net.request(get)).rejects.toThrow(new Os.HostError('unsupported'))
    await expect(Lite.create({ permissions: { net: ['*.test'] } })).rejects.toThrow('unsupported')
    const net = ['local.test', 'other.test']
    const opening = Os.create({ host, permissions: { net } })
    net.length = 0
    host.methods = ['POST']
    await using os = await opening
    const view = os.scope({ permissions }).scope({})
    expect(view.capabilities.net).toStrictEqual({ hosts: ['local.test'], methods: ['GET'] })
    expect(() => view.scope({ permissions: { net: ['other.test'] } })).toThrow('denied')
    const bare = view.scope({ permissions: {} })
    expect(bare.capabilities).toStrictEqual({
      hostTools: [],
      languages: ['js'],
      net: { hosts: [], methods: [] },
    })
    await expect(bare.net.request(get)).rejects.toThrow('denied')
    await expect(view.net.request({ ...get, method: 'POST' })).rejects.toThrow('unsupported')
    for (const name of ['other.test', 'sub.local.test', 'user@local.test', 'local.test:123'])
      await expect(view.net.request({ ...get, url: `https://${name}/` })).rejects.toThrow('denied')
    for (const limits of [
      { maxRequestBytes: 1048577 },
      { maxResponseBytes: 1048577 },
      { maxRedirects: 11 },
      { timeoutMs: 0 },
      { timeoutMs: 60001 },
    ])
      await expect(view.net.request({ ...get, ...limits })).rejects.toThrow('limit')
    expect(db.prepare('SELECT * FROM hops').all()).toStrictEqual([])
  })

  test('claims both hops, preserves binary replies and replays without sending again', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    const host = local(db, endpoint.port)
    await using os = await Lite.create({ host, permissions })
    const upload = {
      argv: ['curl', '-L', '-T', '-', url + 'start'],
      id: 'upload',
      maxResponseBytes: 3,
      stdin: bytes,
    }
    const expected = {
      body: bytes,
      headers: [
        ['X-Test', 'a'],
        ['X-Test', 'b'],
        ['Content-Length', '2'],
        ['Connection', 'close'],
      ],
      protocol: 'HTTP/1.1',
      reason: 'Custom',
      redirects: 1,
      status: 409,
      url: url + 'end',
    }
    expect(await os.net.request(upload)).toStrictEqual(expected)
    await using resumed = await Lite.create({ host, permissions })
    expect(await resumed.net.request(upload)).toStrictEqual(expected)
    const rows = db.prepare('SELECT * FROM hops ORDER BY hop').all()
    expect(
      rows.map((row) => [row.id, row.hop, row.binding, JSON.parse(String(row.plan))]),
    ).toStrictEqual(
      ['start', 'end'].map((path, i) => [
        'upload',
        i,
        host.binding,
        {
          body: '00ff',
          follow: true,
          headers: [],
          maxResponseBytes: 3 - i,
          method: 'PUT',
          url: url + path,
        },
      ]),
    )
    await expect(os.net.request({ ...upload, stdin: Uint8Array.of(1) })).rejects.toThrow('conflict')
    expect(endpoint.paths).toStrictEqual(['PUT /start', 'PUT /end'])
  })

  test('bounds ordered response pairs and combined UTF-8 metadata independently', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    for (const id of ['fields62', 'size16384']) {
      const reply = await os.net.request({ ...get, id, url: url + id })
      expect(reply.status).toBe(409)
    }
    for (const id of ['fields63', 'size16385'])
      await expect(os.net.request({ ...get, id, url: url + id })).rejects.toThrow('limit')
  })

  test('charges redirect bodies, rechecks grants and saves failures', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    const start = { ...get, follow: true, url: url + 'start' }
    await expect(os.net.request({ ...start, maxRedirects: 0 })).rejects.toThrow('redirect')
    await expect(os.net.request({ ...start, id: 'away', url: url + 'away' })).rejects.toThrow(
      'denied',
    )
    await expect(
      os.net.request({ ...start, id: 'send', method: 'POST', body: bytes, maxRequestBytes: 3 }),
    ).rejects.toThrow('limit')
    for (let i = 0; i < 2; i++) {
      await expect(
        os.net.request({ ...start, id: 'read-limit', maxResponseBytes: 2 }),
      ).rejects.toThrow('limit')
      await expect(os.net.request({ ...get, id: 'drop', url: url + 'drop' })).rejects.toThrow(
        'transport',
      )
    }
    expect(endpoint.paths).toStrictEqual([
      'GET /start',
      'GET /away',
      'POST /start',
      'GET /start',
      'GET /end',
      'GET /drop',
    ])
  })

  test('grants guest GET only with a caller identity and derives the effect from the call', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    await using os = await Os.create({ host: local(db, endpoint.port), permissions })
    const source = `text((await tools.fetch('https://local.test/')).body)`
    expect((await os.js.exec({ source })).status).toBe('failed')
    expect((await os.js.exec({ source, networkId: 'job', tools: [] })).status).toBe('failed')
    const bad = `await tools.fetch({method:'POST',url:'https://local.test/'})`
    expect((await os.js.exec({ source: bad, networkId: 'job' })).status).toBe('failed')
    expect(await os.js.exec({ source, networkId: 'job' })).toStrictEqual({
      code: 0,
      output: [{ type: 'text', text: '[0,255]' }],
      status: 'exited',
    })
    expect(db.prepare('SELECT id FROM hops').get()?.id).toBe('["job",1]')
    for (const networkId of ['', '"'.repeat(130), 'x'.repeat(241)])
      expect(await os.js.exec({ source, networkId })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
    const twice = await os.js.exec({ source: `${source};${source}`, networkId: 'job' })
    expect(twice.status).toBe('failed')
    expect(endpoint.paths).toStrictEqual(['GET /'])
  })

  test('saves transport timeouts without changing their code on replay', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    const host = local(db, endpoint.port)
    const fetch = host.fetch
    host.fetch = async (hop) => {
      await fetch(hop)
      throw new Os.HostError('timeout')
    }
    await using os = await Lite.create({ host, permissions })
    for (let i = 0; i < 2; i++) await expect(os.net.request(get)).rejects.toThrow('timeout')
    expect(endpoint.paths).toStrictEqual(['GET /'])
  })

  test('passes cancellation and bounds a pending response by the earlier deadline', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    const controller = new AbortController()
    endpoint.server.once('request', () => controller.abort())
    const hold = { ...get, url: url + 'hold' }
    await expect(os.net.request({ ...hold, signal: controller.signal })).rejects.toThrow(
      'cancelled',
    )
    await expect(os.net.request(hold)).rejects.toThrow('uncertain')
    await expect(
      os.net.request({ ...hold, id: 'timeout', deadline: performance.now() + 100 }),
    ).rejects.toThrow('timeout')
  })

  test('rejects late journal answers even if a finish committed or a claim found a reply', async () => {
    await using endpoint = await listen()
    using db = new Sqlite.DatabaseSync(':memory:')
    const storage = local(db, endpoint.port)
    for (const stage of ['finish', 'claim']) {
      const controller = new AbortController()
      const host: Net.Host = {
        ...storage,
        async claim(effect) {
          const result = await storage.claim(effect)
          if (stage === 'claim') controller.abort()
          return result
        },
        async finish(effect, outcome) {
          await storage.finish(effect, outcome)
          if (stage === 'finish') controller.abort()
        },
      }
      await using os = await Lite.create({ host, permissions })
      await expect(os.net.request({ ...get, signal: controller.signal })).rejects.toThrow(
        'cancelled',
      )
    }
    expect(endpoint.paths).toStrictEqual(['GET /'])
  })

  test('never repeats a hop cut by SIGKILL', async () => {
    await using endpoint = await listen()
    using directory = Fs.mkdtempDisposableSync(Path.join(System.tmpdir(), 'zembed-network-'))
    const file = Path.join(directory.path, 'journal.db')
    const child = Child.spawn(
      process.execPath,
      ['--import', './scripts/resolve.ts', 'test/NetworkChild.ts', file, String(endpoint.port)],
      { timeout: 4000 },
    )
    endpoint.server.once('request', () => child.kill('SIGKILL'))
    expect(await once(child, 'exit')).toStrictEqual([null, 'SIGKILL'])
    using db = new Sqlite.DatabaseSync(file)
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    await expect(os.net.request({ ...get, id: 'cut', url: url + 'hold' })).rejects.toThrow(
      'uncertain',
    )
    expect(endpoint.paths).toStrictEqual(['GET /hold'])
  })
})
