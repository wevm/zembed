/** Edit one observed file without starting an interpreter, then read its metadata. @module */
import { github, live } from 'zembed/backends'
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/price.txt': '19' },
  tools: [fs()],
})

const reader = sandbox.scope({ permissions: { read: ['/work/price.txt'] } })
const { file } = await reader.fs.readText('price.txt')
reader.revoke()
const result = await sandbox.fs.edit(file, { oldText: '19', newText: '21' })
console.log(result.status)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
await sandbox.fs.chmod('price.txt', 0o600)
await sandbox.fs.utimes('price.txt', new Date(0), new Date(1_000))
await sandbox.fs.symlink('price.txt', 'latest')
await sandbox.fs.link('price.txt', 'copy.txt')
const { mode, mtimeMs, nlink } = await sandbox.fs.stat('latest')
console.log(mode.toString(8), mtimeMs, nlink, (await sandbox.fs.lstat('latest')).type)

// A GitHub mount pins its tree and preloads at create. A harness routes its requests, as this
// fetch does with a one-file repository whose blob SHA is from `git hash-object`.
const commit = '0123456789abcdef0123456789abcdef01234567'
const tree = {
  tree: [
    { path: 'README.md', sha: '45b983be36b73c0788dc9cbcb76cbb80fc7bb057', size: 3, type: 'blob' },
  ],
  truncated: false,
}
const fetch = async (url: string | URL | Request) => {
  if (String(url).endsWith('?recursive=1')) return Response.json(tree)
  if (String(url).endsWith('/README.md')) return new Response('hi\n')
  return new Response(null, { status: 404 })
}
await using mounted = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/repo': github({ fetch, owner: 'wevm', preload: ['*.md'], ref: commit, repo: 'demo' }),
      },
    }),
  ],
})
await mounted.fs.writeFile('/repo/README.md', 'edited')
console.log((await mounted.fs.changes('/repo')).version === commit)

// A live mount leaves a file to one outside worker. A claim fences older sessions, and a retry
// with the same ID returns the saved reply instead of appending twice.
const saved = new Map<string, { bytes: Uint8Array; revision: number }>()
let log = { bytes: new TextEncoder().encode('started\n'), revision: 1 }
const binding = { incarnation: '1', provider: 'local', tenant: 'team', workspace: 'notes' }
await using shared = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/notes': live({
          binding,
          maxBytes: 1024,
          worker: {
            binding: () => binding,
            claim: () => 1,
            execute: (_, request) => {
              const prior = saved.get(request.id)
              if (prior) return prior
              log = {
                bytes: new Uint8Array([...log.bytes, ...request.bytes]),
                revision: log.revision + 1,
              }
              saved.set(request.id, log)
              return log
            },
          },
        }),
      },
    }),
  ],
})
const session = await shared.fs.claim('/notes')
const note = {
  bytes: new TextEncoder().encode('done\n'),
  id: 'note-1',
  op: 'append',
  path: '/notes/log',
} as const
await session.execute(note)
console.log((await session.execute(note)).revision)
