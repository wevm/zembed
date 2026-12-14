/** Drive stored owners through the recovery image and real stores. @module */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import { Os, Recovery } from 'zembed'
import { javascript } from 'zembed/programs'

const cat = { id: 'copy', name: 'cat', stdin: Uint8Array.of(65, 66) } as const
const pipe = { ...cat, name: 'pipe' } as const
const scripts = [
  { grants: 4, name: 'python', source: 'x = 40\nprint(x + 2)', stdout: '42\n' },
  { grants: 8, name: 'sh', source: 'printf hi | cat', stdout: 'hi' },
] as const

describe('createStored', () => {
  test('denies ambient programs and requires both grants for a pipeline', async () => {
    for (const grants of [undefined, 1, 2] as const) {
      const store = Recovery.memory()
      const os = await Os.createStored(grants === undefined ? { store } : { grants, store })
      const before = await store.load('default')
      // @ts-expect-error No ambient JavaScript interpreter.
      await expect(os.spawn({ ...cat, name: 'js' })).rejects.toMatchObject({
        code: 'not-checkpointable',
      })
      await expect(os.spawn(pipe)).rejects.toMatchObject({ code: 'permission-denied' })
      if (grants !== 1)
        await expect(os.spawn(cat)).rejects.toMatchObject({ code: 'permission-denied' })
      expect(await store.load('default')).toStrictEqual(before)
    }
  })

  test('rejects invalid policy, names and inputs before publishing', async () => {
    const store = Recovery.memory()
    for (const fuel of [0, 1.5, 1000001, 2 ** 32 + 1])
      await expect(Os.createStored({ fuel, store })).rejects.toMatchObject({ code: 'invalid' })
    await expect(Os.createStored({ id: 'bad/id', store })).rejects.toMatchObject({
      code: 'invalid',
    })
    const os = await Os.createStored({ grants: 1, store })
    await expect(Os.createStored({ store })).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(os.spawn({ ...cat, id: 'a'.repeat(65) })).rejects.toMatchObject({
      code: 'invalid',
    })
    await expect(os.spawn({ ...cat, stdin: new Uint8Array(4097) })).rejects.toMatchObject({
      code: 'invalid',
    })
    await os.spawn({ ...cat, stdin: new Uint8Array(4096) })
    await os.cancel()
    expect(await os.wait('copy')).toStrictEqual({
      fuel: 0,
      status: 'cancelled',
      stdout: new Uint8Array(),
    })
    await expect(os.spawn(cat)).rejects.toMatchObject({ code: 'busy' })
  })

  test('holds exclusivity across writes and keeps a local receipt', async () => {
    const os = await Os.createStored({ grants: 1, store: Recovery.memory() })
    const spawning = os.spawn(cat)
    await expect(os.cancel()).rejects.toMatchObject({ code: 'busy' })
    await spawning
    await expect(os.getJob('missing')).rejects.toMatchObject({ code: 'not-found' })
    const waiting = os.wait('copy')
    await expect(os.getJob('copy')).rejects.toMatchObject({ code: 'busy' })
    const result = await waiting
    expect(result.status).toBe('exited')
    result.stdout.fill(0)
    expect(await os.getJob('copy')).toStrictEqual({ ...result, stdout: cat.stdin })
    await expect(os.spawn(pipe)).rejects.toMatchObject({ code: 'busy' })
  })
})

async function pendingAppend(lib: readonly ('node' | 'web')[] = []) {
  await using vm = await Os.create({ programs: [javascript({ lib })] })
  const cell = vm.js.spawn({ source: `text(await tools.append('B'))` })
  try {
    expect(cell.state.pending).toStrictEqual([{ id: 1, input: 'B', name: 'append', type: 'tool' }])
    return {
      arguments: new TextEncoder().encode('"B"'),
      call: 1,
      id: 'copy',
      snapshot: cell.snapshot(),
      tool: 'append',
    }
  } finally {
    cell.close()
  }
}

async function pendingPair() {
  await using vm = await Os.create({ programs: [javascript()] })
  const source = `await tools.edit(await Promise.all([tools.next(0), tools.next(0)]))`
  const cell = vm.js.spawn({ source })
  try {
    const calls = [1, 2].map((call) => ({ arguments: Uint8Array.of(48), call, tool: 'next' }))
    expect(cell.state.pending).toStrictEqual([
      { id: 1, input: 0, name: 'next', type: 'tool' },
      { id: 2, input: 0, name: 'next', type: 'tool' },
    ])
    return { calls, id: 'copy', snapshot: cell.snapshot() }
  } finally {
    cell.close()
  }
}

describe('checkpointBatch', () => {
  test('bounds calls, arguments, replies and both snapshots', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 16, store })
    const id = 'copy'
    const args = new TextEncoder().encode('0'.padEnd(256))
    const calls = Array.from({ length: 8 }, (_, i) => ({
      arguments: args,
      call: i + 1,
      tool: 'x'.repeat(64),
    }))
    const snapshot = new Uint8Array(20480)
    const request = { calls, id, snapshot }
    const invalid = { code: 'invalid' }
    const before = await store.load('default')
    for (const change of [
      { calls: calls.slice(1, 2) },
      { calls: calls.concat(calls) },
      { calls: calls.map((row) => ({ ...row, call: 1 })) },
      { calls: calls.map((row) => ({ ...row, call: row.call + 2 ** 32 })) },
      { calls: calls.map((row) => ({ ...row, arguments: Uint8Array.of(123) })) },
      { calls: calls.map((row) => ({ ...row, arguments: new Uint8Array(257) })) },
      { snapshot: new Uint8Array(20481) },
    ])
      await expect(os.checkpointBatch({ ...request, ...change })).rejects.toMatchObject(invalid)
    expect(await store.load('default')).toStrictEqual(before)

    await os.checkpointBatch(request)
    await os.acceptBatch(request)
    for (const size of [0, 513])
      await expect(
        os.recordReply({ call: 1, id, reply: new Uint8Array(size) }),
      ).rejects.toMatchObject(invalid)
    const replies = calls.map((row) => ({
      call: row.call,
      reply: new Uint8Array(512).fill(row.call),
    }))
    for (const row of replies) await os.recordReply({ ...row, id })
    await expect(os.acceptBatch(request)).rejects.toMatchObject({ code: 'busy' })
    await expect(
      os.advanceBatch({ call: 1, id, snapshot: new Uint8Array(20481) }),
    ).rejects.toMatchObject(invalid)
    await os.advanceBatch({ call: 1, id, snapshot })
    expect(await os.getBatch(id)).toStrictEqual({
      calls,
      cursor: 1,
      fuel: 8,
      phase: 'recorded',
      replies,
      snapshot,
    })
  })
})

describe('acceptBatch', () => {
  test('requires fresh grants, exact inputs and enough fuel for all calls', async () => {
    const store = Recovery.memory()
    const request = await pendingPair()
    const denied = { code: 'permission-denied' }
    const other = await Os.createStored({ grants: 15, id: 'other', store })
    await expect(other.checkpointBatch(request)).rejects.toMatchObject(denied)
    const small = await Os.createStored({ fuel: 1, grants: 16, id: 'small', store })
    await small.checkpointBatch(request)
    await expect(small.acceptBatch(request)).rejects.toMatchObject({ code: 'limited' })

    const os = await Os.createStored({ grants: 16, store })
    const copy = structuredClone(request)
    const saving = os.checkpointBatch(copy)
    copy.snapshot.fill(0)
    copy.calls[0]?.arguments.fill(0)
    await saving
    const before = await store.load('default')
    await expect(Os.restoreStored({ grants: 15, store, takeover: true })).rejects.toMatchObject(
      denied,
    )
    await expect(os.fork({ fuel: 10, grants: 16, id: 'branch' })).rejects.toMatchObject({
      code: 'not-checkpointable',
    })
    const { calls, id, snapshot } = request
    const duplicate = calls.map((row) => ({ ...row, call: 1 }))
    await expect(os.acceptBatch({ calls: duplicate, id, snapshot })).rejects.toMatchObject({
      code: 'invalid',
    })
    for (const change of [
      { calls: calls.toReversed() },
      { calls: calls.map((row) => ({ ...row, arguments: Uint8Array.of(48, 32) })) },
      { calls: calls.map((row) => ({ ...row, tool: 'other' })) },
      { id: 'other' },
      { snapshot: copy.snapshot },
    ])
      await expect(os.acceptBatch({ ...request, ...change })).rejects.toMatchObject(denied)
    expect(await store.load('default')).toStrictEqual(before)
    expect(await os.getBatch(id)).toStrictEqual({
      calls,
      cursor: 0,
      fuel: 0,
      phase: 'intent',
      replies: [],
      snapshot,
    })
    const cloned = structuredClone(request)
    const accepting = os.acceptBatch(cloned)
    cloned.snapshot.fill(0)
    cloned.calls[1]?.arguments.fill(0)
    await accepting
    await expect(os.acceptBatch(request)).rejects.toMatchObject({ code: 'busy' })
  })
})

describe('recordReply', () => {
  test('fences the old writer and seals a partial batch without replay', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 16, store })
    const request = await pendingPair()
    const { calls, id, snapshot } = request
    const busy = { code: 'busy' }
    const first = { call: 2, reply: Uint8Array.of(66) }
    const last = { call: 1, id, reply: Uint8Array.of(65) }
    await os.checkpointBatch(request)
    await expect(os.recordReply(last)).rejects.toMatchObject(busy)
    await os.acceptBatch(request)
    await expect(os.recordReply({ ...last, call: 3 })).rejects.toMatchObject({
      code: 'permission-denied',
    })
    await os.recordReply({ ...first, id })
    await expect(os.recordReply({ ...first, id })).rejects.toMatchObject(busy)
    await expect(os.advanceBatch({ call: 2, id, snapshot })).rejects.toMatchObject(busy)
    const next = await Os.restoreStored({ grants: 16, store, takeover: true })
    await expect(os.recordReply(last)).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(next.recordReply(last)).rejects.toMatchObject(busy)
    await expect(next.acceptBatch(request)).rejects.toMatchObject(busy)
    await expect(next.advanceBatch({ call: 2, id, snapshot })).rejects.toMatchObject(busy)
    expect(await next.getBatch(id)).toStrictEqual({
      calls,
      cursor: 0,
      fuel: 2,
      phase: 'uncertain',
      replies: [first],
      snapshot,
    })
  })
})

describe('advanceBatch', () => {
  test('retains receipt order and restores only the suffix after takeover', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 16, store })
    const request = await pendingPair()
    const { calls, id, snapshot } = request
    await os.checkpointBatch(request)
    await os.acceptBatch(request)
    const replies = [2, 1].map((call) => ({ call, reply: Uint8Array.of(64 + call) }))
    for (const reply of replies) await os.recordReply({ ...reply, id })
    await expect(os.advanceBatch({ call: 1, id, snapshot })).rejects.toMatchObject({
      code: 'permission-denied',
    })

    await using vm = await Os.create({ programs: [javascript()] })
    const cell = vm.js.restore({ snapshot })
    try {
      cell.resolve({ id: 2, value: 'B' })
      const updated = cell.snapshot()
      await os.advanceBatch({ call: 2, id, snapshot: updated })
      const next = await Os.restoreStored({ grants: 16, store, takeover: true })
      await expect(os.getBatch(id)).rejects.toMatchObject({ code: 'ownership-lost' })
      const saved = await next.getBatch(id)
      expect(saved).toStrictEqual({
        calls,
        cursor: 1,
        fuel: 2,
        phase: 'recorded',
        replies,
        snapshot: updated,
      })
      const restored = vm.js.restore({ snapshot: saved.snapshot })
      try {
        expect(restored.state.pending.map((entry) => entry.id)).toStrictEqual([1])
        restored.resolve({ id: 1, value: 'A' })
        expect(restored.state.pending).toStrictEqual([
          { id: 3, input: ['A', 'B'], name: 'edit', type: 'tool' },
        ])
        const final = { call: 1, id, snapshot: restored.snapshot() }
        await next.advanceBatch(final)
        await expect(next.advanceBatch(final)).rejects.toMatchObject({ code: 'busy' })
        expect(await next.getBatch(id)).toStrictEqual({
          ...saved,
          cursor: 2,
          snapshot: final.snapshot,
        })
      } finally {
        restored.close()
      }
    } finally {
      cell.close()
    }
  })
})

describe('checkpointCell', () => {
  test.each(['node', 'web'] as const)('stores a waiting %s cell', async (image) => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 16, store })
    const request = await pendingAppend([image])
    await os.checkpointCell(request)
    const next = await Os.restoreStored({ grants: 16, store, takeover: true })
    expect((await next.getCell(request.id)).snapshot).toStrictEqual(request.snapshot)
  })

  test('requires fresh grants and excludes ordinary job operations', async () => {
    const store = Recovery.memory()
    const request = await pendingAppend()
    const denied = { code: 'permission-denied' }
    const unsupported = { code: 'not-checkpointable' }
    const other = await Os.createStored({ grants: 15, id: 'other', store })
    await expect(other.checkpointCell(request)).rejects.toMatchObject(denied)
    const os = await Os.createStored({ grants: 31, store })
    const copy = structuredClone(request)
    const saving = os.checkpointCell(copy)
    copy.arguments.fill(0)
    copy.snapshot.fill(0)
    await saving
    const before = await store.load('default')
    await expect(os.scope({ fuel: 10, grants: 15 })).rejects.toMatchObject(denied)
    await expect(Os.restoreStored({ grants: 15, store, takeover: true })).rejects.toMatchObject(
      denied,
    )
    await expect(os.fork({ fuel: 10, grants: 31, id: 'child' })).rejects.toMatchObject(unsupported)
    await expect(os.step()).rejects.toMatchObject(unsupported)
    await expect(os.wait('copy')).rejects.toMatchObject(unsupported)
    expect(await store.load('default')).toStrictEqual(before)
    expect(await store.load('child')).toBeNull()
    const { id, ...effect } = request
    expect(await os.getCell(id)).toStrictEqual({
      ...effect,
      fuel: 0,
      phase: 'intent',
      reply: new Uint8Array(),
    })
  })

  test('bounds the wire fields before publication', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 16, store })
    const request = await pendingAppend()
    const before = await store.load('default')
    for (const change of [
      { arguments: new Uint8Array() },
      { arguments: new Uint8Array(257) },
      { arguments: Uint8Array.of(123) },
      { arguments: Uint8Array.of(34, 255, 34) },
      { arguments: new TextEncoder().encode('"\\ud800"') },
      { call: 0 },
      { call: 1.5 },
      { call: 2 ** 32 + 1 },
      { snapshot: new Uint8Array() },
      { snapshot: new Uint8Array(16385) },
      { tool: 'bad/name' },
      { tool: 'a'.repeat(65) },
    ])
      await expect(os.checkpointCell({ ...request, ...change })).rejects.toMatchObject({
        code: 'invalid',
      })
    expect(await store.load('default')).toStrictEqual(before)
  })
})

describe('acceptEffect', () => {
  test('compares the whole authorized request before charging once', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ fuel: 1, grants: 16, store })
    const request = await pendingAppend()
    await os.checkpointCell(request)
    const before = await store.load('default')
    const snapshot = request.snapshot.slice()
    snapshot[0] = (snapshot[0] ?? 0) ^ 1
    const denied = { code: 'permission-denied' }
    await expect(os.acceptEffect({ ...request, call: 0 })).rejects.toMatchObject({
      code: 'invalid',
    })
    for (const change of [
      { arguments: new TextEncoder().encode('"C"') },
      { arguments: new TextEncoder().encode('"B" ') },
      { call: 2 },
      { id: 'another' },
      { snapshot },
      { tool: 'other' },
    ]) {
      const altered = { ...request, ...change }
      const accepting = os.acceptEffect(altered)
      Object.assign(altered, request)
      await expect(accepting).rejects.toMatchObject(denied)
    }
    expect(await store.load('default')).toStrictEqual(before)
    const copy = structuredClone(request)
    const accepting = os.acceptEffect(copy)
    copy.snapshot.fill(0)
    copy.arguments.fill(0)
    await expect(os.getCell('copy')).rejects.toMatchObject({ code: 'busy' })
    await accepting
    await expect(os.acceptEffect(request)).rejects.toMatchObject({ code: 'busy' })
    const { id, ...effect } = request
    const reply = cat.stdin
    await expect(os.recordEffect({ call: 2, id, reply })).rejects.toMatchObject(denied)
    for (const size of [0, 513])
      await expect(
        os.recordEffect({ call: 1, id, reply: new Uint8Array(size) }),
      ).rejects.toMatchObject({ code: 'invalid' })
    await os.recordEffect({ call: 1, id, reply })
    const next = await Os.restoreStored({ grants: 16, store, takeover: true })
    await expect(os.getCell(id)).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(next.acceptEffect(request)).rejects.toMatchObject({ code: 'busy' })
    const result = await next.getCell(id)
    expect(result).toStrictEqual({ ...effect, fuel: 1, phase: 'recorded', reply })
    await using vm = await Os.create({ programs: [javascript()] })
    const cell = vm.js.restore({ snapshot: result.snapshot })
    try {
      const value = new TextDecoder().decode(result.reply)
      expect(cell.resolve({ id: result.call, value })).toStrictEqual({
        events: [{ text: 'AB', type: 'text' }],
        pending: [],
        status: 'done',
      })
    } finally {
      cell.close()
    }
  })

  test('rejects a takeover between the read fence and the accepting exchange', async () => {
    const store = Recovery.memory()
    const request = await pendingAppend()
    let race = false
    const os = await Os.createStored({
      grants: 16,
      store: {
        async compareExchange(options) {
          if (race) await Os.restoreStored({ grants: 16, store, takeover: true })
          return store.compareExchange(options)
        },
        load: store.load,
      },
    })
    await os.checkpointCell(request)
    race = true
    await expect(os.acceptEffect(request)).rejects.toMatchObject({ code: 'ownership-lost' })
    const next = await Os.restoreStored({ grants: 16, store, takeover: true })
    await next.acceptEffect(request)
    const survivor = await Os.restoreStored({ grants: 16, store, takeover: true })
    await expect(
      next.recordEffect({ call: 1, id: 'copy', reply: cat.stdin }),
    ).rejects.toMatchObject({ code: 'ownership-lost' })
    expect(await survivor.getCell('copy')).toMatchObject({ fuel: 1, phase: 'uncertain' })
  })
})

describe('spawnPythonFiles', () => {
  const binding = Uint8Array.from({ length: 32 }, (_, i) => i + 1)
  const busy = { code: 'busy' }
  const denied = { code: 'permission-denied' }
  const empty = new Uint8Array()
  const id = 'copy'
  const source = "print(open('log').read())"
  const read = { binding, call: 1, data: empty, kind: 'read', path: 'log' } as const

  test('requires the Python and journal grants and a bounded invocation', async () => {
    for (const grants of [4, 16] as const) {
      const os = await Os.createStored({ grants, store: Recovery.memory() })
      await expect(
        os.spawnPythonFiles({ binding, id, read: true, source, write: false }),
      ).rejects.toMatchObject(denied)
    }
    const os = await Os.createStored({ grants: 20, store: Recovery.memory() })
    const job = { binding, id, read: true, source, write: false }
    for (const change of [
      { binding: new Uint8Array(32) },
      { binding: binding.subarray(1) },
      { source: 'é'.repeat(2049) },
      { source: '\ud800' },
    ]) {
      await expect(os.spawnPythonFiles({ ...job, ...change })).rejects.toMatchObject({
        code: 'invalid',
      })
    }
    await os.spawnPythonFiles(job)
    expect(await os.getPythonFile(id)).toBeNull()
    await expect(os.fork({ fuel: 100000, grants: 20, id: 'child' })).rejects.toMatchObject({
      code: 'not-checkpointable',
    })
  })

  test('counts UTF-8 bytes across the approval and read limits', async () => {
    const os = await Os.createStored({ grants: 20, store: Recovery.memory() })
    const source = "print(open('é').read())"
    await os.spawnPythonFiles({ binding, id, read: true, source, write: false })
    await expect(os.wait(id)).rejects.toMatchObject(busy)
    const request = { ...read, path: 'é' }
    expect(await os.getPythonFile(id)).toStrictEqual({ ...request, phase: 'intent' })

    // The two path bytes and data share 12 KiB. A mismatch at the cap reaches the bridge.
    const data = new Uint8Array(12287)
    await expect(os.acceptPythonFile({ ...request, data, id })).rejects.toMatchObject({
      code: 'invalid',
    })
    await expect(
      os.acceptPythonFile({ ...request, data: data.subarray(1), id }),
    ).rejects.toMatchObject(denied)
    await os.acceptPythonFile({ ...request, id })
    const text = 'é'.repeat(2048)
    const reply = new TextEncoder().encode(text)
    await os.recordPythonFile({ binding, call: 1, data: reply, id, status: 'ok' })
    expect((await os.wait(id)).stdout).toStrictEqual(new TextEncoder().encode(`${text}\n`))
  })

  test('fences stale approval and fails a lost dispatch without replay', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 20, store })
    await os.spawnPythonFiles({ binding, id, read: true, source, write: false })
    await expect(os.wait(id)).rejects.toMatchObject(busy)
    await expect(os.step()).rejects.toMatchObject(busy)
    const request = { ...read, id }
    const next = await Os.restoreStored({ grants: 20, store, takeover: true })
    await expect(os.acceptPythonFile(request)).rejects.toMatchObject({ code: 'ownership-lost' })
    expect(await next.getPythonFile(id)).toStrictEqual({ ...read, phase: 'intent' })
    await expect(next.acceptPythonFile({ ...request, id: 'other' })).rejects.toMatchObject({
      code: 'not-found',
    })
    for (const change of [
      { binding: new Uint8Array(32).fill(1) },
      { call: 2 },
      { kind: 'write' },
      { path: 'other' },
    ] as const) {
      await expect(next.acceptPythonFile({ ...request, ...change })).rejects.toMatchObject(denied)
    }

    const token = binding.slice()
    const acceptance = next.acceptPythonFile({ ...request, binding: token })
    token.fill(0)
    await acceptance
    expect(await next.getPythonFile(id)).toStrictEqual({ ...read, phase: 'accepted' })
    await expect(next.acceptPythonFile(request)).rejects.toMatchObject(busy)
    const survivor = await Os.restoreStored({ grants: 20, store, takeover: true })
    await expect(
      next.recordPythonFile({ binding, call: 1, data: empty, id, status: 'ok' }),
    ).rejects.toMatchObject({ code: 'ownership-lost' })
    expect((await survivor.getJob(id)).status).toBe('failed')
    expect(await survivor.getPythonFile(id)).toBeNull()
  })

  test('rejects stale append receipts and delivers the recorded read once', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 20, store })
    const source = "open('log', 'a').write('B')\nprint(open('log').read())"
    await os.spawnPythonFiles({ binding, id, read: true, source, write: true })
    const append = { ...read, kind: 'append' } as const
    const first = { binding, call: 1, data: empty, id, status: 'ok' } as const
    await expect(os.wait(id)).rejects.toMatchObject(busy)
    expect(await os.getPythonFile(id)).toStrictEqual({ ...append, phase: 'intent' })
    await os.acceptPythonFile({ ...append, id })
    await os.recordPythonFile(first)
    await expect(os.recordPythonFile(first)).rejects.toMatchObject(busy)

    const second = { ...append, call: 2, data: Uint8Array.of(66) }
    await expect(os.wait(id)).rejects.toMatchObject(busy)
    expect(await os.getPythonFile(id)).toStrictEqual({ ...second, phase: 'intent' })
    await expect(
      os.acceptPythonFile({ ...second, data: Uint8Array.of(65), id }),
    ).rejects.toMatchObject(denied)
    await os.acceptPythonFile({ ...second, id })
    await expect(os.recordPythonFile(first)).rejects.toMatchObject(denied)
    await os.recordPythonFile({ ...first, call: 2 })

    await expect(os.wait(id)).rejects.toMatchObject(busy)
    expect(await os.getPythonFile(id)).toStrictEqual({ ...read, call: 3, phase: 'intent' })
    await os.acceptPythonFile({ ...read, call: 3, id })
    await expect(os.recordPythonFile(first)).rejects.toMatchObject(denied)
    for (const data of [Uint8Array.of(255), new Uint8Array(4097)]) {
      await expect(os.recordPythonFile({ ...first, call: 3, data })).rejects.toMatchObject({
        code: 'invalid',
      })
    }
    await os.recordPythonFile({ ...first, call: 3, data: Uint8Array.of(65, 66) })
    const next = await Os.restoreStored({ grants: 20, store, takeover: true })
    expect(await next.getPythonFile(id)).toBeNull()
    const result = await next.wait(id)
    expect(result.status).toBe('exited')
    expect(result.stdout).toStrictEqual(Uint8Array.of(65, 66, 10))
  })
})

describe('spawnScript', () => {
  test('retains a failed interpreter receipt after integer overflow', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 4, store })
    const source = new TextEncoder().encode('print(1)\nprint(9223372036854775807 + 1)')
    await os.spawnScript({ id: 'sum', name: 'python', source })
    const result = await os.wait('sum')
    expect(result.status).toBe('failed')
    expect(result.stdout).toStrictEqual(Uint8Array.of(49, 10))
    const next = await Os.restoreStored({ grants: 4, store })
    expect(await next.wait('sum')).toStrictEqual(result)
  })

  test.each(scripts)('cannot recover a removed $name grant', async (script) => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 15, store })
    const grants = script.name === 'python' ? 11 : 7
    await os.scope({ fuel: 100, grants })
    const next = await Os.restoreStored({ grants: 15, store, takeover: true })
    const child = await next.fork({ fuel: 100, grants: 15, id: 'child' })
    const source = new TextEncoder().encode(script.source)
    for (const owner of [next, child]) {
      await expect(
        owner.spawnScript({ id: 'copy', name: script.name, source }),
      ).rejects.toMatchObject({
        code: 'permission-denied',
      })
      await owner.spawn(cat)
    }
  })

  test('rejects extra capabilities and nonportable source without publishing', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 15, store })
    const before = await store.load('default')
    const source = new TextEncoder().encode('import os'.padEnd(4096))
    const python = { id: 'copy', name: 'python', source } as const
    const unsupported = { code: 'not-checkpointable' }
    await expect(os.spawnScript(python)).rejects.toMatchObject(unsupported)
    for (const line of ['cat /work/input', 'printf hi > out', 'echo $HOME', 'curl example.org']) {
      const source = new TextEncoder().encode(line)
      await expect(os.spawnScript({ id: 'copy', name: 'sh', source })).rejects.toMatchObject(
        unsupported,
      )
    }
    const shell = new TextEncoder().encode('printf hi | cat')
    await expect(
      // @ts-expect-error The portable shell accepts no stdin.
      os.spawnScript({ id: 'copy', name: 'sh', source: shell, stdin: cat.stdin }),
    ).rejects.toMatchObject(unsupported)
    // @ts-expect-error No ambient interpreter.
    await expect(os.spawnScript({ ...python, name: 'bash' })).rejects.toMatchObject(unsupported)
    const oversized = { ...python, source: new Uint8Array(4097) }
    await expect(os.spawnScript(oversized)).rejects.toMatchObject({ code: 'invalid' })
    expect(await store.load('default')).toStrictEqual(before)
  })
})

describe('fork', () => {
  test('keeps the parent independent after the child exhausts its inherited budget', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const store = Recovery.sqlite(db)
    const os = await Os.createStored({ grants: 3, store })
    await os.spawn(pipe)
    // The pipeline emits A on its fifth quantum.
    for (let i = 0; i < 5; i++) await os.step()
    const before = await store.load('default')
    const options = { fuel: 5, grants: 3, id: 'branch' } as const
    const child = await os.fork(options)
    await expect(os.fork(options)).rejects.toMatchObject({ code: 'ownership-lost' })
    const limited = { fuel: 5, status: 'limited', stdout: Uint8Array.of(65) }
    expect(await child.wait('copy')).toStrictEqual(limited)
    expect(await store.load('default')).toStrictEqual(before)
    expect(await os.wait('copy')).toMatchObject({ status: 'exited', stdout: pipe.stdin })
    const restored = await Os.restoreStored({ grants: 3, id: options.id, store })
    expect(await restored.wait('copy')).toStrictEqual(limited)
  })

  test('rejects a stale source without creating a child', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 1, store })
    await Os.restoreStored({ grants: 1, store, takeover: true })
    await expect(os.fork({ fuel: 10, grants: 1, id: 'child' })).rejects.toMatchObject({
      code: 'ownership-lost',
    })
    expect(await store.load('child')).toBeNull()
  })

  test('checks source bytes even when the token matches', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const store = Recovery.sqlite(db)
    const os = await Os.createStored({ grants: 1, store })
    db.exec('UPDATE zembed_heads SET head = zeroblob(length(head))')
    await expect(os.fork({ fuel: 10, grants: 1, id: 'child' })).rejects.toMatchObject({
      code: 'storage',
    })
    expect(await store.load('child')).toBeNull()
  })
})

describe('scope', () => {
  test('cannot overwrite a takeover with a stale policy', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 3, store })
    const next = await Os.restoreStored({ grants: 3, store, takeover: true })
    await expect(os.scope({ fuel: 1, grants: 0 })).rejects.toMatchObject({
      code: 'ownership-lost',
    })
    await next.spawn(pipe)
    expect(await next.wait('copy')).toMatchObject({ status: 'exited', stdout: pipe.stdin })
  })

  test('retains nested restrictions through forks and fresh authorization', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 3, store })
    await os.scope({ fuel: 2, grants: 1 })
    await os.scope({ fuel: 1000000, grants: 3 })
    const child = await os.fork({ fuel: 10, grants: 3, id: 'child' })
    await expect(child.spawn(pipe)).rejects.toMatchObject({ code: 'permission-denied' })
    await expect(os.spawn(pipe)).rejects.toMatchObject({ code: 'permission-denied' })
    await os.spawn(cat)
    await os.scope({ fuel: 1, grants: 1 })
    await os.suspend()
    await expect(Os.restoreStored({ store })).rejects.toMatchObject({ code: 'permission-denied' })
    const next = await Os.restoreStored({ grants: 3, store })
    expect(await next.wait('copy')).toMatchObject({ fuel: 1, status: 'limited' })
    await child.spawn(cat)
    expect(await child.wait('copy')).toMatchObject({ fuel: 2, status: 'limited' })
  })

  test('refuses missing grants, spent fuel and terminal checkpoints', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 3, store })
    await os.spawn(pipe)
    await os.step()
    await os.step()
    const before = await store.load('default')
    for (const [policy, code] of [
      [{ fuel: 10, grants: 1 }, 'permission-denied'],
      [{ fuel: 1, grants: 3 }, 'limited'],
    ] as const) {
      await expect(os.scope(policy)).rejects.toMatchObject({ code })
      await expect(os.fork({ ...policy, id: 'child' })).rejects.toMatchObject({ code })
    }
    expect(await store.load('default')).toStrictEqual(before)
    await os.cancel()
    await expect(os.scope({ fuel: 10, grants: 3 })).rejects.toMatchObject({ code: 'busy' })
    await expect(os.fork({ fuel: 10, grants: 3, id: 'child' })).rejects.toMatchObject({
      code: 'busy',
    })
    expect(await store.load('child')).toBeNull()
  })

  test('requires explicit bounded policies and rejects unsupported options', async () => {
    const store = Recovery.memory()
    const os = await Os.createStored({ grants: 3, store })
    const before = await store.load('default')
    for (const policy of [
      { fuel: 1 },
      { grants: 1 },
      { fuel: 0, grants: 1 },
      { fuel: 1000001, grants: 1 },
      { fuel: 1, grants: 32 },
      { fuel: 1, grants: 1.5 },
    ] as const) {
      // @ts-expect-error Reject incomplete and out-of-range policies from JavaScript.
      await expect(os.scope(policy)).rejects.toMatchObject({ code: 'invalid' })
      // @ts-expect-error Fork must not apply creation defaults either.
      await expect(os.fork({ ...policy, id: 'child' })).rejects.toMatchObject({ code: 'invalid' })
    }
    const options = { fuel: 1, grants: 0, id: 'child' } as const
    await expect(os.scope(options)).rejects.toMatchObject({ code: 'not-checkpointable' })
    for (const id of ['default', 'bad/id'])
      await expect(os.fork({ ...options, id })).rejects.toMatchObject({ code: 'invalid' })
    const extra = { ...options, store }
    await expect(os.fork(extra)).rejects.toMatchObject({ code: 'not-checkpointable' })
    expect(await store.load('default')).toStrictEqual(before)
    expect(await store.load('child')).toBeNull()
  })
})

describe('restoreStored', () => {
  test.each([18304, 18305, 51072, 51073])(
    'rejects a malformed %i-byte head without publication',
    async (size) => {
      const store = Recovery.memory()
      const head = new Uint8Array(size)
      await store.compareExchange({ expected: null, head, id: 'default' })
      const before = await store.load('default')
      await expect(Os.restoreStored({ store })).rejects.toMatchObject({ code: 'storage' })
      expect(await store.load('default')).toStrictEqual(before)
    },
  )

  test('demands fresh grants and narrows fuel after a clean release', async () => {
    const store = Recovery.memory()
    const options = { grants: 3, id: 'test-1', store } as const
    await expect(Os.restoreStored(options)).rejects.toMatchObject({ code: 'not-found' })
    const os = await Os.createStored(options)
    await os.spawn(pipe)
    await os.step()
    await os.suspend()
    await expect(os.step()).rejects.toMatchObject({ code: 'ownership-lost' })
    const released = await store.load(options.id)
    await expect(Os.restoreStored({ ...options, grants: 1 })).rejects.toMatchObject({
      code: 'permission-denied',
    })
    expect(await store.load(options.id)).toStrictEqual(released)
    const next = await Os.restoreStored({ ...options, fuel: 1 })
    expect(await next.wait('copy')).toMatchObject({ fuel: 1, status: 'limited' })
  })

  test('admits only one claimant at the same released token', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const store = Recovery.sqlite(db)
    const os = await Os.createStored({ grants: 3, store })
    await os.spawn(pipe)
    await os.suspend()

    // Both contenders load the release before either can publish its claim.
    const barrier = Promise.withResolvers<void>()
    let pending = 2
    const race: Recovery.Store = {
      compareExchange: store.compareExchange,
      async load(id) {
        const row = await store.load(id)
        if (--pending === 0) barrier.resolve()
        await barrier.promise
        return row
      },
    }
    const claims = await Promise.allSettled([
      Os.restoreStored({ grants: 3, store: race }),
      Os.restoreStored({ grants: 3, store: race }),
    ])
    const winners = claims.filter((result) => result.status === 'fulfilled')
    expect(winners).toHaveLength(1)
    expect(claims.find((result) => result.status === 'rejected')?.reason).toMatchObject({
      code: 'ownership-lost',
    })
    expect(await winners[0]?.value.wait('copy')).toMatchObject({
      status: 'exited',
      stdout: pipe.stdin,
    })
  })

  test('fences the old writer without refreshing its snapshot', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const options = { grants: 3, store: Recovery.sqlite(db) } as const
    const os = await Os.createStored(options)
    await os.spawn(pipe)
    await expect(Os.restoreStored(options)).rejects.toMatchObject({ code: 'busy' })
    const next = await Os.restoreStored({ ...options, takeover: true })
    await next.step()
    await expect(os.step()).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(os.getJob('copy')).rejects.toMatchObject({ code: 'ownership-lost' })
    const receipt = await next.wait('copy')
    expect(receipt).toMatchObject({ status: 'exited', stdout: pipe.stdin })
    const retained = await Os.restoreStored(options)
    expect(await retained.wait('copy')).toStrictEqual(receipt)
  })

  test.each(['getJob', 'wait'] as const)('rejects a stale terminal %s', async (action) => {
    const options = { grants: 1, store: Recovery.memory() } as const
    const os = await Os.createStored(options)
    await os.spawn(cat)
    const result = await os.wait('copy')
    const next = await Os.restoreStored(options)
    await expect(os[action]('copy')).rejects.toMatchObject({ code: 'ownership-lost' })
    expect(await next.getJob('copy')).toStrictEqual(result)
  })

  test('rejects a damaged head even if its token still matches', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const os = await Os.createStored({ grants: 1, store: Recovery.sqlite(db) })
    await os.spawn(cat)
    db.exec('UPDATE zembed_heads SET head = substr(head, 1, length(head) - 1)')
    await expect(os.getJob('copy')).rejects.toMatchObject({ code: 'storage' })
    await expect(os.step()).rejects.toMatchObject({ code: 'ownership-lost' })
  })

  test('publishes the limited receipt only once', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const os = await Os.createStored({ fuel: 1, grants: 1, store: Recovery.sqlite(db) })
    await os.spawn(cat)
    db.exec(`CREATE TRIGGER unique_head BEFORE UPDATE ON zembed_heads
      WHEN OLD.head = NEW.head BEGIN SELECT RAISE(FAIL, 'redundant'); END`)
    expect(await os.wait('copy')).toMatchObject({ fuel: 1, status: 'limited' })
  })

  test('never resumes after a failed SQLite commit', async () => {
    using db = new Sqlite.DatabaseSync(':memory:')
    const store = Recovery.sqlite(db)
    const os = await Os.createStored({ grants: 1, store })
    db.exec('BEGIN')
    await expect(os.spawn(cat)).rejects.toMatchObject({ code: 'storage' })
    db.exec('ROLLBACK')
    await expect(os.spawn(cat)).rejects.toMatchObject({ code: 'ownership-lost' })
  })

  test.each(['output', 'reservation', 'python', 'sh', 'js'])(
    'recovers unacknowledged %s after SIGKILL',
    async (cut) => {
      const dir = Fs.mkdtempSync(Path.join(import.meta.dirname, 'recovery-'))
      try {
        const path = Path.join(dir, 'owner.sqlite')
        if (cut === 'js') Fs.writeFileSync(`${path}.output`, 'A')
        const child = Child.spawnSync(
          process.execPath,
          ['--import', './scripts/resolve.ts', 'test/RecoveryKill.ts', path, cut],
          {
            encoding: 'utf8',
            // Node and Vitest assign different offsets to the same TypeScript sources.
            env: { NODE_V8_COVERAGE: process.env.NODE_V8_COVERAGE ? dir : '' },
            timeout: 5000,
          },
        )
        expect(child.signal, child.stderr).toBe('SIGKILL')
        using db = new Sqlite.DatabaseSync(path)
        const store = Recovery.sqlite(db)
        if (cut === 'js') {
          const next = await Os.restoreStored({ grants: 16, store, takeover: true })
          const { fuel, phase, reply, ...effect } = await next.getCell('copy')
          expect({ fuel, phase, reply }).toStrictEqual({
            fuel: 1,
            phase: 'uncertain',
            reply: new Uint8Array(),
          })
          await expect(next.acceptEffect({ ...effect, id: 'copy' })).rejects.toMatchObject({
            code: 'busy',
          })
          await expect(
            next.recordEffect({ call: 1, id: 'copy', reply: cat.stdin }),
          ).rejects.toMatchObject({ code: 'busy' })
          expect(Fs.readFileSync(`${path}.output`, 'utf8')).toBe('AB')
          return
        }
        const script = scripts.find((item) => item.name === cut)
        const options = { grants: script?.grants ?? 3, store } as const
        await expect(Os.restoreStored(options)).rejects.toMatchObject({ code: 'busy' })
        if (script)
          await expect(
            Os.restoreStored({ grants: 3, store, takeover: true }),
          ).rejects.toMatchObject({
            code: 'permission-denied',
          })
        const next = await Os.restoreStored({ ...options, takeover: true })
        const control = await Os.createStored({ ...options, id: 'control' })
        if (script) {
          expect(await next.getJob('copy')).toStrictEqual({
            fuel: 1,
            status: 'running',
            stdout: new Uint8Array(),
          })
          const source = new TextEncoder().encode(script.source)
          await control.spawnScript({ id: 'copy', name: script.name, source })
          const baseline = await control.wait('copy')
          expect(await next.wait('copy')).toStrictEqual({
            fuel: baseline.fuel,
            status: 'exited',
            stdout: new TextEncoder().encode(script.stdout),
          })
          return
        }
        expect(await next.getJob('copy')).toStrictEqual({
          fuel: cut === 'output' ? 5 : 6,
          status: 'running',
          stdout: Uint8Array.of(65),
        })
        await control.spawn(pipe)
        const baseline = await control.wait('copy')
        expect(await next.wait('copy')).toStrictEqual({
          fuel: baseline.fuel + Number(cut === 'reservation'),
          status: 'exited',
          stdout: pipe.stdin,
        })
      } finally {
        Fs.rmSync(dir, { force: true, recursive: true })
      }
    },
  )
})
