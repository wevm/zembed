/** Persist a mounted shell job and its worker receipts in SQLite. @module */
import { DatabaseSync } from 'node:sqlite'
import { Recovery } from 'zembed'
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'
import { binding, worker } from './worker.js'

using db = new DatabaseSync(':memory:')
const grants = { maxBytes: 128, read: true, write: true }

await using os = await Os.create({
  mounts: { '/w': { binding, grants, worker: worker(db) } },
  programs: [fs(), sh()],
})

const view = os.scope({
  limits: { fuel: 100_000, memoryBytes: 8 << 20 },
  programs: ['fs', 'sh', 'cat', 'printf'],
})

const source = 'printf hello >> /w/log; cat /w/log'
const store = Recovery.sqlite(db)

// Keep the same job ID and source until the store returns the final receipt.
for (let step = 0; step < 16; step++) {
  const result = await view.sh.advance({ job: 'script', source, store })
  if (!result) continue

  console.log(result.exitCode, new TextDecoder().decode(result.stdout))
  break
}
