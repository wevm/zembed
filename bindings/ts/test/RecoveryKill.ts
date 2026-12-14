/** Kill the owner between a SQLite commit and its acknowledgment. @module */
import * as Assert from 'node:assert/strict'
import * as Sqlite from 'node:sqlite'
import { Os, Recovery } from 'zembed'

const path = process.argv[2]
if (!path) throw new Error('Missing database path.')
const sqlite = Recovery.sqlite(new Sqlite.DatabaseSync(path))
// Creation and spawn each commit once. Each poll reserves and then publishes.
const cut = process.argv[3] === 'output' ? 2 + 2 * 5 : 2 + 2 * 5 + 1
let commits = 0
const store: Recovery.Store = {
  async compareExchange(options) {
    const result = await sqlite.compareExchange(options)
    if (result.status === 'stored' && ++commits === cut) process.kill(process.pid, 'SIGKILL')
    return result
  },
  load: sqlite.load,
}

const os = await Os.createStored({ grants: 3, store })
await os.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
for (let i = 0; i < 5; i++) await os.step()
Assert.deepEqual(await os.getJob('copy'), { fuel: 5, status: 'running', stdout: Uint8Array.of(65) })
await os.step()
