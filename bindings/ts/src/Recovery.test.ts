/** Drive stored owners through the recovery image and real stores. @module */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import { Os, Recovery } from 'zembed'

const cat = { id: 'copy', name: 'cat', stdin: Uint8Array.of(65, 66) } as const
const pipe = { ...cat, name: 'pipe' } as const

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

describe('restore', () => {
  test('demands fresh grants and narrows fuel after a clean release', async () => {
    const store = Recovery.memory()
    const options = { grants: 3, id: 'test-1', store } as const
    await expect(Os.restore(options)).rejects.toMatchObject({ code: 'not-found' })
    const os = await Os.createStored(options)
    await os.spawn(pipe)
    await os.step()
    await os.suspend()
    await expect(os.step()).rejects.toMatchObject({ code: 'ownership-lost' })
    const released = await store.load(options.id)
    await expect(Os.restore({ ...options, grants: 1 })).rejects.toMatchObject({
      code: 'permission-denied',
    })
    expect(await store.load(options.id)).toStrictEqual(released)
    const next = await Os.restore({ ...options, fuel: 1 })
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
      Os.restore({ grants: 3, store: race }),
      Os.restore({ grants: 3, store: race }),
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
    await expect(Os.restore(options)).rejects.toMatchObject({ code: 'busy' })
    const next = await Os.restore({ ...options, takeover: true })
    await next.step()
    await expect(os.step()).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(os.getJob('copy')).rejects.toMatchObject({ code: 'ownership-lost' })
    const receipt = await next.wait('copy')
    expect(receipt).toMatchObject({ status: 'exited', stdout: pipe.stdin })
    const retained = await Os.restore(options)
    expect(await retained.wait('copy')).toStrictEqual(receipt)
  })

  test.each(['getJob', 'wait'] as const)('rejects a stale terminal %s', async (action) => {
    const options = { grants: 1, store: Recovery.memory() } as const
    const os = await Os.createStored(options)
    await os.spawn(cat)
    const result = await os.wait('copy')
    const next = await Os.restore(options)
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

  test.each(['output', 'reservation'])('recovers unacknowledged %s after SIGKILL', async (cut) => {
    const dir = Fs.mkdtempSync(Path.join(import.meta.dirname, 'recovery-'))
    try {
      const path = Path.join(dir, 'owner.sqlite')
      const child = Child.spawnSync(
        process.execPath,
        ['--import', './scripts/resolve.ts', 'test/RecoveryKill.ts', path, cut],
        { encoding: 'utf8', timeout: 5000 },
      )
      expect(child.signal, child.stderr).toBe('SIGKILL')
      using db = new Sqlite.DatabaseSync(path)
      const options = { grants: 3, store: Recovery.sqlite(db) } as const
      await expect(Os.restore(options)).rejects.toMatchObject({ code: 'busy' })
      const next = await Os.restore({ ...options, takeover: true })
      expect(await next.getJob('copy')).toStrictEqual({
        fuel: cut === 'output' ? 5 : 6,
        status: 'running',
        stdout: Uint8Array.of(65),
      })
      const control = await Os.createStored({ ...options, id: 'control' })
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
  })
})
