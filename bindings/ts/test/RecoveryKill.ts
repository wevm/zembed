/** Kill the owner after a durable commit or an external append. @module */
import * as Assert from 'node:assert/strict'
import * as Fs from 'node:fs'
import * as Sqlite from 'node:sqlite'
import { Os, Recovery } from 'zembed'
import { javascript } from 'zembed/programs'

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

if (name === 'js') {
  const os = await Os.createStored({ grants: 16, store: sqlite })
  await using vm = await Os.create({ programs: [javascript()] })
  const cell = vm.js.spawn({ source: `text(await tools.append('B'))` })
  try {
    Assert.deepEqual(cell.state.pending, [{ id: 1, input: 'B', name: 'append', type: 'tool' }])
    const request = {
      arguments: new TextEncoder().encode('"B"'),
      call: 1,
      id: 'copy',
      snapshot: cell.snapshot(),
      tool: 'append',
    }
    await os.checkpointCell(request)
    await os.acceptEffect(request)
    Fs.appendFileSync(`${path}.output`, 'B')
    process.kill(process.pid, 'SIGKILL')
  } finally {
    cell.close()
  }
} else if (script) {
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
