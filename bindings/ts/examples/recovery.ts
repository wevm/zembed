/** Exchange a raw portable checkpoint with another host through stdin and stdout. @module */
import * as Assert from 'node:assert/strict'
import * as Fs from 'node:fs'
import { Os, Recovery } from 'zembed'
import { javascript } from 'zembed/programs'

const command = process.argv[2]
const file = /^(crash|resume)-(file|accepted|recorded)$/.test(command ?? '')
const other = /^((create|resume)(-js|-lost|-order|-python|-sh)?|crash-order)$/
if (!command || (!file && !other.test(command)))
  throw new Error('Expected a create, resume or crash command.')
const [action, name] = command.split('-')
const journal = name === 'js' || name === 'lost' || name === 'order'
const grants = (() => {
  if (file) return 20
  if (journal) return 16
  if (name === 'python') return 4
  if (name === 'sh') return 8
  return 3
})()
const store = Recovery.memory()
const pending = [{ id: 1, input: 'B', name: 'append', type: 'tool' }]
const encoder = new TextEncoder()

// Observe the winner, delivery order and input order independently. Never dispatch the edit.
const source = `
  const tasks = [tools.next(0), tools.next(0), tools.next(0)]
  let order = ''
  for (const task of tasks) task.then(v => { order += v })
  const winner = await Promise.race(tasks)
  const values = await Promise.all(tasks)
  await tools.edit(winner + '/' + order + '/' + values.join(''))
`

async function ordered(os: Recovery.Owner) {
  const id = 'copy'
  const calls = [1, 2, 3].map((call) => ({ arguments: encoder.encode('0'), call, tool: 'next' }))
  const waits = calls.map((entry) => ({ id: entry.call, input: 0, name: 'next', type: 'tool' }))
  const saved = action === 'resume' ? await os.getBatch(id) : undefined
  if (saved) {
    Assert.equal(saved.phase, 'recorded')
    Assert.equal(saved.fuel, 3)
    Assert.deepEqual(saved.calls, calls)
  }

  await using vm = await Os.create({ programs: [javascript()] })
  const cell = saved ? vm.js.restore({ snapshot: saved.snapshot }) : vm.js.spawn({ source })
  try {
    if (!saved) {
      const [, , , order, cursor] = process.argv
      Assert.ok(order && [...order].sort().join('') === 'ABC')
      Assert.ok(cursor && /^[012]$/.test(cursor))
      Assert.deepEqual(cell.state.pending, waits)
      const request = { calls, id, snapshot: cell.snapshot() }
      await os.checkpointBatch(request)
      await os.acceptBatch(request)
      for (const value of order) {
        const call = 'ABC'.indexOf(value) + 1
        await os.recordReply({ call, id, reply: encoder.encode(value) })
      }
    }

    const batch = saved ?? (await os.getBatch(id))
    const end = saved ? batch.replies.length : Number(process.argv[4])
    const remaining = batch.replies.slice(batch.cursor)
    const expected = waits.filter((wait) => remaining.some((entry) => entry.call === wait.id))
    Assert.deepEqual(cell.state.pending, expected)
    for (const entry of batch.replies.slice(batch.cursor, end)) {
      const { call, reply } = entry
      Assert.deepEqual(reply, Uint8Array.of(64 + call))
      cell.resolve({ id: call, value: new TextDecoder().decode(reply) })
      await os.advanceBatch({ call, id, snapshot: cell.snapshot() })
    }
    if (saved) {
      const [edit] = cell.state.pending
      Assert.equal(cell.state.pending.length, 1)
      Assert.ok(edit?.type === 'tool' && edit.id === 4 && edit.name === 'edit')
      Assert.ok(typeof edit.input === 'string')
      process.stdout.write(edit.input)
    }
  } finally {
    cell.close()
  }
}

async function pythonFile(os: Recovery.Owner) {
  // This example trusts one invocation token for a fixed tenant, workspace, source and revision.
  const binding = Uint8Array.from({ length: 32 }, (_, i) => i + 1)
  const id = 'copy'
  if (action === 'crash') {
    const source = "print(open('log').read())"
    await os.spawnPythonFiles({ binding, id, read: true, source, write: false })
    await Assert.rejects(os.wait(id), { code: 'busy' })
  }

  if (action === 'crash' || name === 'file') {
    const request = { binding, call: 1, data: new Uint8Array(), kind: 'read', path: 'log' } as const
    Assert.deepEqual(await os.getPythonFile(id), { ...request, phase: 'intent' })
    if (action === 'crash' && name === 'file') return
    await os.acceptPythonFile({ ...request, id })
    if (name === 'accepted') return
    await os.recordPythonFile({ binding, call: 1, data: encoder.encode('AB'), id, status: 'ok' })
  }

  if (action === 'resume') {
    Assert.equal(await os.getPythonFile(id), null)
    if (name === 'accepted') {
      const job = await os.getJob(id)
      Assert.equal(job.status, 'failed')
      process.stdout.write(job.status)
      return
    }
    const job = await os.wait(id)
    Assert.equal(job.status, 'exited')
    process.stdout.write(job.stdout)
  }
}

if (action === 'create' || action === 'crash') {
  const os = await Os.createStored({ grants, store })
  if (file) await pythonFile(os)
  else if (name === 'order') await ordered(os)
  else if (journal) {
    await using vm = await Os.create({ programs: [javascript()] })
    const cell = vm.js.spawn({ source: `text(await tools.append('B'))` })
    try {
      Assert.deepEqual(cell.state.pending, pending)
      const request = {
        arguments: encoder.encode('"B"'),
        call: 1,
        id: 'copy',
        snapshot: cell.snapshot(),
        tool: 'append',
      }
      await os.checkpointCell(request)
      await os.acceptEffect(request)
      if (name === 'js') await os.recordEffect({ call: 1, id: 'copy', reply: encoder.encode('AB') })
    } finally {
      cell.close()
    }
  } else if (name === 'python' || name === 'sh') {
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
  if (!journal && !file) await os.suspend()
  const row = await store.load('default')
  if (!row) throw new Error('Missing head.')
  if (action === 'crash') {
    const length = Buffer.alloc(4)
    length.writeUInt32LE(row.head.length)
    process.stdout.write(length)
    await new Promise<void>((resolve, reject) => {
      process.stdout.write(row.head, (error) => (error ? reject(error) : resolve()))
    })
    Fs.readSync(0, new Uint8Array(1))
  } else process.stdout.write(row.head)
} else {
  const bytes = new Uint8Array(28 << 10)
  let length = 0
  for await (const chunk of process.stdin) {
    if (length + chunk.length > bytes.length) throw new Error('Head exceeds capacity.')
    bytes.set(chunk, length)
    length += chunk.length
  }
  const head = bytes.subarray(0, length)
  const result = await store.compareExchange({ expected: null, head, id: 'default' })
  if (result.status !== 'stored') throw new Error('Cannot install head.')
  const os = await Os.restoreStored({ grants, store, takeover: journal || file })
  if (file) await pythonFile(os)
  else if (name === 'order') await ordered(os)
  else if (journal) {
    const entry = await os.getCell('copy')
    Assert.equal(entry.call, 1)
    Assert.equal(entry.tool, 'append')
    Assert.deepEqual(entry.arguments, encoder.encode('"B"'))
    Assert.equal(entry.fuel, 1)
    Assert.equal(entry.phase, name === 'js' ? 'recorded' : 'uncertain')
    if (entry.phase === 'uncertain') process.stdout.write(entry.phase)
    else {
      await using vm = await Os.create({ programs: [javascript()] })
      const cell = vm.js.restore({ snapshot: entry.snapshot })
      try {
        Assert.deepEqual(cell.state.pending, pending)
        const value = new TextDecoder().decode(entry.reply)
        const state = cell.resolve({ id: entry.call, value })
        Assert.equal(state.status, 'done')
        const output = state.events[0]
        Assert.ok(output?.type === 'text')
        process.stdout.write(output.text)
      } finally {
        cell.close()
      }
    }
  } else {
    const job = await os.wait('copy')
    if (job.status !== 'exited') throw new Error(job.status)
    if (!name) Assert.equal(job.fuel, 12)
    process.stdout.write(job.stdout)
  }
}
