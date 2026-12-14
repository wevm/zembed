/** List and remove a file through a live shell on a SQLite workspace. @module */
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'
import { binding, worker } from './worker.js'

using db = new DatabaseSync(':memory:')
const grants = { list: true, maxBytes: 1024, read: true, remove: true, write: true }

await using os = await Os.create({
  mounts: { '/w': { binding, grants, worker: worker(db) } },
  programs: [fs(), sh()],
})

const result = await os.sh.exec({
  source: 'printf hello >> /w/log; ls /w; cat /w/log; rm -f /w/log',
})

console.log(result.exitCode, new TextDecoder().decode(result.stdout))
