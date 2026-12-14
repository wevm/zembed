/** Bind local.test to an isolated loopback fixture with a SQLite journal. @module */
import { once } from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as OsPath from 'node:os'
import * as Path from 'node:path'
import { Net, Os } from 'zembed'
import { network } from 'zembed/programs'

/** Map only this fixture's approved HTTPS name to a local HTTP listener. */
export function local(journal: Net.Journal, port: number): Net.Host {
  return {
    ...journal,
    binding: `local.test:${port}`,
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
    methods: ['GET', 'HEAD', 'POST', 'PUT'],
  }
}

if (import.meta.main) {
  await using server = Http.createServer((_, reply) => reply.end('ok'))
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')

  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('Missing port.')

  using dir = Fs.mkdtempDisposableSync(Path.join(OsPath.tmpdir(), 'network-'))
  const options = { owner: 'project', path: Path.join(dir.path, 'net.db') }

  // Supply create once. A restart must reopen the same owner without resetting its quota.
  Net.sqlite({ ...options, create: 3 }).close()
  using db = Net.sqlite(options)

  await using os = await Os.create({
    host: local(db, address.port),
    permissions: { net: ['local.test'] },
    programs: [network('curl')],
  })

  // The direct request, curl and JavaScript share the same three requests.
  const reply = await os.net.request({ id: 'read', method: 'GET', url: 'https://local.test/' })
  console.log(reply.status, new TextDecoder().decode(reply.body))

  const job = await os.command.exec({
    args: ['https://local.test/'],
    name: 'curl',
    networkId: 'job',
  })
  console.log(job.status, new TextDecoder().decode(job.stdout))

  const result = await os.js.exec({
    networkId: 'run',
    source: `text((await tools.fetch('https://local.test/')).body)`,
  })
  console.log(result)
}
