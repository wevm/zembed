/** Lose a real worker process at the second append in a bulk call. @module */
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import { binding, worker } from '../examples/worker.js'

using db = new DatabaseSync(process.argv[2]!)
const journal = worker(db, (point, id) => {
  if (point === process.argv[3] && id === 'b') process.kill(process.pid, 'SIGKILL')
})
const grants = { maxBytes: 32, read: true, write: true }
await using os = await Os.create({
  mounts: { '/w': { binding, grants, worker: journal } },
  programs: [fs()],
})
const session = await os.mount()
await session.bulk([
  { bytes: new Uint8Array([65]), id: 'a', op: 'append', path: '/w/a' },
  { bytes: new Uint8Array([66]), id: 'b', op: 'append', path: '/w/b' },
])
