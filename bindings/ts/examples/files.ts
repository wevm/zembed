/** Edit one observed file without starting an interpreter, then read its metadata. @module */
import { github, live } from 'zembed/backends'
import { Runtime } from 'zembed/lite'
import { fs, sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/price.txt': '19' },
  tools: [fs()],
})

const reader = runtime.scope({ permissions: { read: ['/work/price.txt'] } })
const { file } = await reader.fs.readText('price.txt')
reader.revoke()
const result = await runtime.fs.edit(file, { oldText: '19', newText: '21' })
console.log(result.status)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
await runtime.fs.chmod('price.txt', 0o600)
await runtime.fs.utimes('price.txt', new Date(0), new Date(1_000))
await runtime.fs.symlink('price.txt', 'latest')
await runtime.fs.link('price.txt', 'copy.txt')
const { mode, mtimeMs, nlink } = await runtime.fs.stat('latest')
console.log(mode.toString(8), mtimeMs, nlink, (await runtime.fs.lstat('latest')).type)

// A GitHub mount pins its tree and preloads at create. A harness routes its requests, as this
// fetch does with a one-file repository whose blob SHA is from `git hash-object`.
const commit = '0123456789abcdef0123456789abcdef01234567'
const tree = {
  tree: [
    { path: 'README.md', sha: '45b983be36b73c0788dc9cbcb76cbb80fc7bb057', size: 3, type: 'blob' },
  ],
  truncated: false,
}
const person = { date: '2023-11-14T22:13:20Z', email: 'ann@example.com', name: 'Ann' }
const start = {
  author: person,
  committer: person,
  message: 'Start',
  tree: { sha: '444a8fa98e219b9ee8585973bba9425676aba452' },
}
const fetch = async (url: string | URL | Request) => {
  if (String(url).endsWith('?recursive=1')) return Response.json(tree)
  if (String(url).includes('/commits?'))
    return Response.json([{ commit: start, parents: [], sha: commit }])
  if (String(url).endsWith('/README.md')) return new Response('hi\n')
  return new Response(null, { status: 404 })
}
const repo = github({
  fetch,
  history: 1,
  owner: 'wevm',
  preload: ['*.md'],
  ref: commit,
  repo: 'demo',
})
await using mounted = await Runtime.create({ tools: [fs({ mounts: { '/repo': repo } }), sh()] })
await mounted.fs.writeFile('/repo/README.md', 'edited')
const base = await mounted.fs.changes('/repo')
console.log(base.version === commit)

// With `history`, git reads the repository's commits and compares the edit with them.
const git = await mounted.sh.exec('cd /repo && git log --format=%s && git status --short')
console.log(git.stdout) // Start\n M README.md

// A Hand starts from the Brain's edits, and its reply lands against that base, all or none.
await using hand = await Runtime.create({ tools: [fs({ mounts: { '/repo': repo } })] })
await hand.fs.apply('/repo', base, { base: await hand.fs.changes('/repo') })
await hand.fs.writeFile('/repo/NOTES.md', 'tested')
const applied = await mounted.fs.apply('/repo', await hand.fs.changes('/repo'), { base })
console.log(applied.status, applied.paths) // committed [ '/NOTES.md' ]

// A live mount leaves a file to one outside worker. A claim fences older sessions, and a retry
// with the same ID returns the saved reply instead of appending twice.
const saved = new Map<string, { bytes: Uint8Array; revision: number }>()
let log = { bytes: new TextEncoder().encode('started\n'), revision: 1 }
await using shared = await Runtime.create({
  tools: [
    fs({
      mounts: {
        '/notes': live({
          binding: { incarnation: '1', provider: 'local', tenant: 'team', workspace: 'notes' },
          maxBytes: 1024,
          worker: {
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
