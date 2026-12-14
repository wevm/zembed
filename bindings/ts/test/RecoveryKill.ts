/** Kill the owner between a SQLite commit and its acknowledgment. @module */
import * as Assert from 'node:assert/strict'
import * as Sqlite from 'node:sqlite'
import { Os, Recovery } from 'zembed'

const path = process.argv[2]
if (!path) throw new Error('Missing database path.')
const sqlite = Recovery.sqlite(new Sqlite.DatabaseSync(path))
// Creation and spawn each commit once. Each poll reserves and then publishes.
const name = process.argv[3]
const script = name === 'python' || name === 'sh'
const cut = script ? 2 + 2 : 2 + 2 * 5 + Number(name === 'reservation')
let commits = 0
const store: Recovery.Store = {
  async compareExchange(options) {
    const result = await sqlite.compareExchange(options)
    if (result.status === 'stored' && ++commits === cut) process.kill(process.pid, 'SIGKILL')
    return result
  },
  load: sqlite.load,
}

if (script) {
  const os = await Os.createStored({ grants: name === 'python' ? 4 : 8, store })
  const source = new TextEncoder().encode(
    name === 'python' ? 'x = 40\nprint(x + 2)' : 'printf hi | cat',
  )
  await os.spawnScript({ id: 'copy', name, source })
  await os.step()
} else {
  const os = await Os.createStored({ grants: 3, store })
  await os.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
  for (let i = 0; i < 5; i++) await os.step()
  Assert.deepEqual(await os.getJob('copy'), {
    fuel: 5,
    status: 'running',
    stdout: Uint8Array.of(65),
  })
  await os.step()
}
