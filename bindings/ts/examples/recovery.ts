/** Exchange a raw portable checkpoint with another host through stdin and stdout. @module */
import * as Assert from 'node:assert/strict'
import { Os, Recovery } from 'zembed'

const command = process.argv[2]
if (!command || !/^(create|resume)(-python|-sh)?$/.test(command))
  throw new Error('Expected create or resume with an optional -python or -sh suffix.')
const [action, name] = command.split('-')
const grants = (() => {
  if (name === 'python') return 4
  if (name === 'sh') return 8
  return 3
})()
const store = Recovery.memory()

if (action === 'create') {
  const os = await Os.createStored({ grants, store })
  if (name === 'python' || name === 'sh') {
    const source = new TextEncoder().encode(
      name === 'python' ? 'x = 40\nprint(x + 2)' : 'printf hi | cat',
    )
    await os.spawnScript({ id: 'copy', name, source })
    await os.step()
  } else {
    await os.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
    // Suspend after the reader emits A while B remains in the pipe.
    for (let i = 0; i < 5; i++) await os.step()
    Assert.deepEqual(await os.getJob('copy'), {
      fuel: 5,
      status: 'running',
      stdout: Uint8Array.of(65),
    })
  }
  await os.suspend()
  const row = await store.load('default')
  if (!row) throw new Error('Missing head.')
  process.stdout.write(row.head)
} else {
  const bytes = new Uint8Array(16256)
  let length = 0
  for await (const chunk of process.stdin) {
    if (length + chunk.length > bytes.length) throw new Error('Head exceeds capacity.')
    bytes.set(chunk, length)
    length += chunk.length
  }
  const head = bytes.subarray(0, length)
  const result = await store.compareExchange({ expected: null, head, id: 'default' })
  if (result.status !== 'stored') throw new Error('Cannot install head.')
  const os = await Os.restoreStored({ grants, store })
  const job = await os.wait('copy')
  if (job.status !== 'exited') throw new Error(job.status)
  if (!name) Assert.equal(job.fuel, 12)
  process.stdout.write(job.stdout)
}
