/** Drive the HTTP planner against loopback and a real SQLite journal. @module */
import * as Child from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as System from 'node:os'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import { Net, Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { command, network } from 'zembed/programs'
import { local } from '../examples/network.js'

const url = 'https://local.test/'
const get = { id: 'read', method: 'GET', url } as const
const permissions = { net: ['local.test'] }
const bytes = Uint8Array.of(0, 255)

function journal() {
  const directory = Fs.mkdtempDisposableSync(Path.join(System.tmpdir(), 'net-'))
  const path = Path.join(directory.path, 'journal.db')
  const db = Net.sqlite({ create: 1024, owner: 'test', path })
  const reader = new Sqlite.DatabaseSync(path, { readOnly: true })
  return {
    ...db,
    path,
    prepare: reader.prepare.bind(reader),
    [Symbol.dispose]() {
      reader.close()
      db.close()
      directory.remove()
    },
  }
}

async function listen() {
  const paths: string[] = []
  const server = Http.createServer((request, reply) => {
    paths.push(`${request.method} ${request.url}`)
    if (request.headers['x-value']) reply.setHeader('X-Value', request.headers['x-value'])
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

describe('network', () => {
  const curl = { args: [url], name: 'curl', networkId: 'job' }
  const programs = [network('curl'), network('git'), network('wget')] as const

  test('rolls back a missing claim and isolates quotas across owners on one file', async () => {
    await using endpoint = await listen()
    using db = journal()
    const path = db.path
    expect(() => Net.sqlite({ owner: 'missing', path })).toThrow('not-found')
    expect(() => Net.sqlite({ create: 1025, owner: 'test', path })).toThrow('already-exists')
    using second = Net.sqlite({ create: 1, owner: 'peer', path })
    using writer = new Sqlite.DatabaseSync(path)
    writer.exec(`CREATE TRIGGER interrupt BEFORE INSERT ON zembed_net_hops
      BEGIN SELECT RAISE(IGNORE); END`)
    await using os = await Lite.create({ host: local(second, endpoint.port), permissions })
    await expect(os.net.request(get)).rejects.toThrow('uncertain')
    expect(endpoint.paths).toStrictEqual([])
    writer.exec('DROP TRIGGER interrupt')
    expect((await os.net.request(get)).body).toStrictEqual(bytes)
    await expect(os.net.request({ ...get, id: 'over' })).rejects.toThrow('limit')
    await using first = await Lite.create({ host: local(db, endpoint.port), permissions })
    expect((await first.net.request(get)).body).toStrictEqual(bytes)
    expect(endpoint.paths).toStrictEqual(['GET /', 'GET /'])
  })

  test('reopens a redirect at its next unsent hop without restoring a scoped slot', async () => {
    await using endpoint = await listen()
    using db = journal()
    const request = { ...get, follow: true, url: url + 'start' }
    const options = { owner: 'test', path: db.path }
    for (const [attempt, networkRequests] of [1, 1, 2, 1].entries()) {
      using reopened = Net.sqlite(options)
      await using os = await Lite.create({ host: local(reopened, endpoint.port), permissions })
      const scope = os.scope({ limits: { networkRequests } })
      const result = scope.net.request(request)
      if (attempt < 2) await expect(result).rejects.toThrow('limit')
      else expect((await result).body).toStrictEqual(bytes)
    }
    expect(endpoint.paths).toStrictEqual(['GET /start', 'GET /end'])
    expect(db.prepare('SELECT used FROM zembed_net_owners').get()?.used).toBe(2)
  })

  test('requires explicit registration, transport, grants and one valid job identity', async () => {
    await using endpoint = await listen()
    using db = journal()
    const host = local(db, endpoint.port)
    const denied = new Os.HostError('denied')
    // @ts-expect-error Reject other commands from untyped callers too.
    expect(() => network('sh')).toThrow('unsupported')
    await expect(Lite.create({ programs: [...programs, network('curl')] })).rejects.toThrow(
      'unsupported',
    )
    await using missing = await Lite.create({ permissions, programs })
    expect(() => missing.command.spawn(curl)).toThrow(denied)
    await using os = await Os.create({ host, permissions, programs })
    expect(() => os.scope({ permissions: {} }).command.spawn(curl)).toThrow(denied)
    expect(() => os.scope({ programs: ['git'] }).command.spawn(curl)).toThrow(denied)
    expect(() => os.command.spawn({ name: 'curl' })).toThrow(denied)
    for (const networkId of ['', '"', '\\', 'é', 'x'.repeat(241)])
      expect(() => os.command.spawn({ ...curl, networkId })).toThrow(denied)
    await using branch = await os.fork()
    expect(() => branch.scope({ permissions })).toThrow(denied)
    await expect(branch.net.request(get)).rejects.toThrow(denied)
    expect((await os.command.exec({ ...curl, args: ['https://other.test/'] })).status).toBe(
      'failed',
    )
    expect(db.prepare('SELECT * FROM zembed_net_hops').all()).toStrictEqual([])
    expect(endpoint.paths).toStrictEqual([])
  })

  test('routes binary stdin and stdout through the planner and the job journal', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions, programs })
    const upload = { ...curl, args: ['-T', '-', url], stdin: bytes }
    for (const input of [
      upload,
      upload,
      { ...curl, name: 'wget', networkId: 'download' },
      { args: ['ls-remote', url], name: 'git', networkId: 'refs' },
    ]) {
      const result = await os.command.exec(input)
      expect(result.status).toBe('exited')
      expect(result.stdout).toStrictEqual(bytes)
    }
    expect(
      db
        .prepare('SELECT CAST(id AS TEXT) AS name FROM zembed_net_hops WHERE hop=0 ORDER BY name')
        .all()
        .map((row) => row.name),
    ).toStrictEqual(['["download","net"]', '["job","net"]', '["refs","net"]'])
    expect(endpoint.paths).toStrictEqual([
      'PUT /',
      'GET /',
      'GET /info/refs?service=git-upload-pack',
    ])
  })

  test('grants only one exchange to all pipeline stages together', async () => {
    await using endpoint = await listen()
    using db = journal()
    const pipe = command({
      name: 'pipe',
      run(ctx) {
        if (!ctx.initial) return { type: 'exit', code: ctx.code }
        return { type: 'pipeline', commands: [curl, curl] }
      },
    })
    await using os = await Lite.create({
      host: local(db, endpoint.port),
      permissions,
      programs: [pipe, ...programs],
    })
    expect((await os.command.exec({ name: 'pipe' })).status).toBe('failed')
    expect((await os.command.exec({ name: 'pipe', networkId: 'parent' })).status).toBe('limited')
    expect(endpoint.paths).toStrictEqual(['GET /'])
  })

  test('aborts a pending job and reports the cut claim as uncertain on resume', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions, programs })
    const hold = { ...curl, args: [url + 'hold'] }
    const job = os.command.spawn(hold)
    const pending = job.wait()
    await once(endpoint.server, 'request', { signal: AbortSignal.timeout(2000) })
    expect((await job.cancel()).status).toBe('cancelled')
    expect(await pending).toBe(await job.wait())
    expect((await os.command.exec(hold)).status).toBe('uncertain')
    expect(endpoint.paths).toStrictEqual(['GET /hold'])
  })

  test('enforces absolute hop ceilings across direct calls, redirects, guests and jobs', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Os.create({
      host: local(db, endpoint.port),
      limits: { networkRequests: 4 },
      permissions,
      programs,
    })
    const narrow = os.scope({ limits: { networkRequests: 1 } })
    expect(() => narrow.scope({ limits: { networkRequests: 2 } })).toThrow('limit')
    await expect(narrow.net.request({ ...get, follow: true, url: url + 'start' })).rejects.toThrow(
      'limit',
    )
    expect((await os.scope({ limits: { networkRequests: 1 } }).command.exec(curl)).status).toBe(
      'limited',
    )
    const source = `text((await tools.fetch('${url}guest')).body)`
    expect((await os.js.exec({ source, networkId: 'guest' })).status).toBe('exited')
    const job = { ...curl, networkId: 'allowed' }
    expect((await os.command.exec(job)).status).toBe('exited')
    expect((await os.command.exec(job)).status).toBe('exited')
    const attempts = await Promise.allSettled(
      ['a', 'b'].map((id) => os.net.request({ ...get, id })),
    )
    expect(attempts.map((r) => r.status).sort()).toStrictEqual(['fulfilled', 'rejected'])
    expect((await os.js.exec({ source, networkId: 'blocked' })).status).toBe('failed')
    expect(endpoint.paths).toStrictEqual(['GET /start', 'GET /guest', 'GET /', 'GET /'])
  })

  test('rejects zero budgets before claims and clamps both body directions', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Os.create({ host: local(db, endpoint.port), permissions, programs })
    expect(() => os.scope({ limits: { networkRequests: 1025 } })).toThrow('limit')
    await expect(Lite.create({ limits: { networkRequests: 2 ** 32 } })).rejects.toThrow('limit')
    await using large = await Lite.create({ limits: { networkRequests: 0xffffffff } })
    expect(() => large.scope({ limits: { networkRequests: 2 ** 32 } })).toThrow('limit')
    for (const limits of [{ networkRequests: 0 }, { ioBytes: 0 }]) {
      const view = os.scope({ limits })
      await expect(view.net.request(get)).rejects.toThrow('limit')
      expect((await view.command.exec(curl)).status).toBe('limited')
    }
    const tiny = os.scope({ limits: { ioBytes: 1 } })
    await expect(tiny.net.request({ ...get, method: 'PUT', body: bytes })).rejects.toThrow('limit')
    // Two stdin bytes leave three for the request, response and stdout, one byte each.
    const upload = { ...curl, args: ['-T', '-', url], stdin: bytes }
    const job = os.scope({ limits: { ioBytes: 5 } })
    expect((await job.command.exec(upload)).status).toBe('limited')
    expect(db.prepare('SELECT * FROM zembed_net_hops').all()).toStrictEqual([])
    expect((await job.command.exec(curl)).status).toBe('limited')
    await expect(tiny.net.request(get)).rejects.toThrow('limit')
    const source = `text((await tools.fetch('${url}guest')).body)`
    expect((await os.js.exec({ source, networkId: 'tiny', limits: { ioBytes: 1 } })).status).toBe(
      'failed',
    )
    expect(endpoint.paths).toStrictEqual(['GET /', 'GET /', 'GET /guest'])
  })
})

describe('request', () => {
  test('isolates the next send and the caller from host-owned fields', async () => {
    await using endpoint = await listen()
    using db = journal()
    const localHost = local(db, endpoint.port)
    const host: Net.Host = {
      ...localHost,
      async fetch(hop) {
        const reply = await localHost.fetch(hop)
        Reflect.set(hop.headers[0]!, 1, 'mutated')
        return reply
      },
      async finish(effect, outcome) {
        await db.finish(effect, outcome)
        if ('response' in outcome) {
          outcome.response.body.fill(1)
          Reflect.set(outcome.response.headers[0]!, 1, 'mutated')
        }
      },
    }
    await using os = await Lite.create({ host, permissions })
    for (const id of ['one', 'two']) {
      const reply = await os.net.request({ ...get, headers: [['X-Value', 'original']], id })
      expect(reply.body).toStrictEqual(bytes)
      expect(reply.headers[0]).toStrictEqual(['X-Value', 'original'])
    }
    expect(endpoint.paths).toStrictEqual(['GET /', 'GET /'])
  })

  test('rechecks narrower grants and changed bytes after an identical plan', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    const upload = { ...get, body: bytes.slice(), method: 'PUT' } as const
    expect((await os.net.request(upload)).body).toStrictEqual(bytes)
    expect((await os.net.request(upload)).body).toStrictEqual(bytes)
    const denied = os.scope({ permissions: {} })
    await expect(denied.net.request(upload)).rejects.toThrow('denied')
    await expect(os.net.request({ ...upload, maxRequestBytes: 1 })).rejects.toThrow('limit')
    upload.body[1] = 254
    await expect(os.net.request(upload)).rejects.toThrow('conflict')
    expect(endpoint.paths).toStrictEqual(['PUT /'])
  })

  test('requires both a transport and exact hosts, and only narrows effective grants', async () => {
    using db = journal()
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
    expect(db.prepare('SELECT * FROM zembed_net_hops').all()).toStrictEqual([])
  })

  test('claims both hops, preserves binary replies and replays without sending again', async () => {
    await using endpoint = await listen()
    using db = journal()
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
    const rows = db
      .prepare(`SELECT CAST(id AS TEXT) AS id, hop, CAST(binding AS TEXT) AS binding,
      CAST(plan AS TEXT) AS plan FROM zembed_net_hops ORDER BY hop`)
      .all()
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

  test('keeps malformed saved hex uncertain without repeating the request', async () => {
    await using endpoint = await listen()
    using db = journal()
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    expect((await os.net.request(get)).body).toStrictEqual(bytes)
    using writer = new Sqlite.DatabaseSync(db.path)
    const corrupt = writer.prepare(`UPDATE zembed_net_hops SET outcome =
      CAST(json_set(CAST(outcome AS TEXT), '$.response.body', ?) AS BLOB)`)
    for (const body of ['00f', '00fg']) {
      corrupt.run(body)
      await expect(os.net.request(get)).rejects.toThrow('uncertain')
    }
    expect(endpoint.paths).toStrictEqual(['GET /'])
  })

  test('bounds ordered response pairs and combined UTF-8 metadata independently', async () => {
    await using endpoint = await listen()
    using db = journal()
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
    using db = journal()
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
    using db = journal()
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
    expect(db.prepare('SELECT CAST(id AS TEXT) AS id FROM zembed_net_hops').get()?.id).toBe(
      '["job",1]',
    )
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
    using db = journal()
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
    using db = journal()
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
    using db = journal()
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
      {
        // Raw Node offsets differ from Vitest's transformed modules. Isolate crash artifacts.
        env: { NODE_V8_COVERAGE: process.env.NODE_V8_COVERAGE ? directory.path : '' },
        timeout: 4000,
      },
    )
    endpoint.server.once('request', () => child.kill('SIGKILL'))
    expect(await once(child, 'exit')).toStrictEqual([null, 'SIGKILL'])
    using db = Net.sqlite({ owner: 'test', path: file })
    await using os = await Lite.create({ host: local(db, endpoint.port), permissions })
    await expect(os.net.request({ ...get, id: 'cut', url: url + 'hold' })).rejects.toThrow(
      'uncertain',
    )
    expect(endpoint.paths).toStrictEqual(['GET /hold'])
  })
})
