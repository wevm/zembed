/** Bind local.test to an isolated loopback fixture with a SQLite journal. @module */
import { once } from 'node:events'
import * as Http from 'node:http'
import * as Sqlite from 'node:sqlite'
import * as V8 from 'node:v8'
import { type Net, Os } from 'zembed'
import { network } from 'zembed/programs'

/** Map only this fixture's approved HTTPS name to a local HTTP listener. */
export function local(db: Sqlite.DatabaseSync, port: number): Net.Host {
  db.exec(`CREATE TABLE IF NOT EXISTS hops (
    id TEXT, hop INTEGER, binding TEXT, plan TEXT, outcome BLOB, PRIMARY KEY(id,hop))`)
  const insert = db.prepare('INSERT OR IGNORE INTO hops VALUES (?,?,?,?,NULL)')
  const read = db.prepare('SELECT * FROM hops WHERE id=? AND hop=?')
  const save = db.prepare(`UPDATE hops SET outcome=? WHERE id=? AND hop=?
    AND binding=? AND plan=? AND outcome IS NULL`)

  return {
    binding: `local.test:${port}`,
    async claim(effect) {
      const { binding, hop, id, plan } = effect
      if (insert.run(id, hop, binding, plan).changes) return { status: 'fresh' }
      const row = read.get(id, hop)!
      if (row.binding !== binding || row.plan !== plan) return { status: 'conflict' }
      if (!(row.outcome instanceof Uint8Array)) return { status: 'uncertain' }
      return { outcome: V8.deserialize(Buffer.from(row.outcome)), status: 'saved' }
    },
    async fetch(hop) {
      const url = new URL(hop.url)
      if (url.origin !== 'https://local.test') throw new Error('Unexpected destination.')
      const request = Http.request({
        agent: false,
        headers: ['Host', 'local.test', ...hop.headers.flat()],
        hostname: '127.0.0.1',
        method: hop.method,
        path: url.pathname + url.search,
        port,
        signal: hop.signal,
      })
      const reply = once(request, 'response')
      request.end(hop.body)
      const [message] = (await reply) as [Http.IncomingMessage]
      const body = Buffer.alloc(hop.maxResponseBytes)
      let length = 0
      for await (const chunk of message) {
        if (length + chunk.length > body.length) throw new Os.HostError('limit')
        length += chunk.copy(body, length)
      }
      const fields = message.rawHeaders
      const headers: [string, string][] = []
      for (let i = 0; i < fields.length; i += 2) headers.push([fields[i]!, fields[i + 1]!])
      return {
        body: body.subarray(0, length),
        headers,
        protocol: `HTTP/${message.httpVersion}`,
        reason: message.statusMessage!,
        status: message.statusCode!,
      }
    },
    async finish(effect, outcome) {
      const { binding, hop, id, plan } = effect
      if (!save.run(V8.serialize(outcome), id, hop, binding, plan).changes)
        throw new Error('Conflict.')
    },
    methods: ['GET', 'HEAD', 'POST', 'PUT'],
  }
}

if (import.meta.main) {
  await using server = Http.createServer((_, reply) => reply.end('ok'))
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('Missing port.')
  // A persistent machine opens a file instead of a process-local database.
  using db = new Sqlite.DatabaseSync(':memory:')
  await using os = await Os.create({
    host: local(db, address.port),
    permissions: { net: ['local.test'] },
    programs: [network('curl')],
  })
  const reply = await os.net.request({ id: 'read', method: 'GET', url: 'https://local.test/' })
  console.log(reply.status, new TextDecoder().decode(reply.body))
  const job = await os.command.exec({
    args: ['https://local.test/'],
    name: 'curl',
    networkId: 'job',
  })
  console.log(job.status, new TextDecoder().decode(job.stdout))
  console.log(
    await os.js.exec({
      networkId: 'run',
      source: `text((await tools.fetch('https://local.test/')).body)`,
    }),
  )
}
