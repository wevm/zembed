/** Drive claims, receipts and process loss through the public Wasm host. @module */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs'
import * as OsInfo from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Mount, Os } from 'zembed/lite'
import { command, fs, javascript, sh } from 'zembed/programs'
import { binding, worker, type Point } from '../examples/worker.js'

const a = { bytes: new Uint8Array([65]), id: 'a', op: 'append', path: '/w/a' } as const
const b = { bytes: new Uint8Array([66]), id: 'b', op: 'append', path: '/w/b' } as const
const read = { bytes: new Uint8Array(), id: 'now', op: 'read', path: '/w/a' } as const
const grants = { maxBytes: 32, read: true, write: true }
const denied = new Mount.MountError('denied')

function open(journal: Mount.Worker) {
  return Os.create({ mounts: { '/w': { binding, grants, worker: journal } }, programs: [fs()] })
}

describe('mount', () => {
  test('requires exactly the live root before any claim', async () => {
    using db = new DatabaseSync(':memory:')
    const workspace = { binding, grants, worker: worker(db) }
    const unsupported = new Os.HostError('unsupported')
    // @ts-expect-error Creation takes a root table, not a single mount.
    await expect(Os.create({ mount: workspace, programs: [fs()] })).rejects.toThrow(unsupported)
    for (const mounts of [{}, { '/other': workspace }, { '/w': workspace, '/other': workspace }]) {
      // @ts-expect-error Runtime callers can omit the required root or add another one.
      await expect(Os.create({ mounts, programs: [fs()] })).rejects.toThrow(unsupported)
    }
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
  })

  test('keeps the live worker out of guest tools', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), javascript()],
    })
    for (const name of ['mount', 'fetch', 'env', 'exec']) {
      const source = `await tools.${name}('/w/log')`
      expect(await os.js.exec({ source })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
    }
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
  })

  test('keeps forks, jobs and shells without fs off the live mount', async () => {
    using db = new DatabaseSync(':memory:')
    const probe = command({
      name: 'probe',
      run(ctx) {
        if ('mount' in ctx || 'worker' in ctx) return { type: 'fail' }
        if (ctx.initial) return { id: 1, kind: 'read', path: a.path, type: 'file' }
        return { code: ctx.reply?.type === 'denied' ? 0 : 1, type: 'exit' }
      },
    })
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      permissions: { read: ['/tmp', '/work'], write: ['/tmp', '/work'] },
      programs: [fs(), probe, sh()],
    })
    const session = await os.mount()
    await session.execute(a)
    const forbidden = new Os.HostError('denied')
    await using branch = await os.fork()
    await expect(branch.mount()).rejects.toThrow(denied)
    expect(() => branch.scope({ mount: grants })).toThrow(forbidden)
    await expect(branch.fs.readFile({ path: a.path })).rejects.toThrow(forbidden)
    const shell = os.scope({ programs: ['sh', 'cat'] })
    await expect(shell.sh.exec({ source: 'cat /w/a' })).rejects.toThrow(forbidden)
    expect(await os.command.exec({ name: 'probe' })).toStrictEqual({
      code: 0,
      fuel: 2,
      status: 'exited',
      stderr: new Uint8Array(),
      stdout: new Uint8Array(),
      truncated: false,
    })

    const jobs = os.scope({ programs: ['probe', 'sh'] }).scope({ permissions: {} })
    await expect(jobs.mount()).rejects.toThrow(denied)
    expect(() => jobs.scope({ mount: grants })).toThrow(forbidden)
    expect(() => jobs.scope({ programs: ['fs'] })).toThrow(forbidden)
    expect(() => jobs.scope({ permissions: { read: ['/tmp'] } })).toThrow(forbidden)
    const revoked = os.scope({ mount: { maxBytes: 32 } }).scope({ programs: ['fs'] })
    await expect(revoked.mount()).rejects.toThrow(denied)
    expect(() => revoked.scope({ mount: grants })).toThrow(forbidden)
    expect(await session.execute(read)).toStrictEqual({ bytes: Uint8Array.of(65), revision: 1 })
  })

  test('restores a guest session without a live workspace tool', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), javascript()],
    })
    const session = os.js.session.create()
    try {
      const restored = os.js.session.restore({ snapshot: session.snapshot() })
      try {
        const source = `try { await tools.mount('/w/a') } catch (e) { text(String(e)) }`
        expect(await restored.exec({ source })).toStrictEqual({
          output: [{ text: 'Error: Unknown tool: mount', type: 'text' }],
          status: 'done',
          stored: {},
        })
      } finally {
        restored.close()
      }
    } finally {
      session.close()
    }
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
  })

  test('keeps private and live grants independent', async () => {
    using db = new DatabaseSync(':memory:')
    await using bare = await Os.create({ programs: [fs()] })
    await expect(bare.mount()).rejects.toThrow(denied)
    expect(() => bare.scope({ mount: grants })).toThrow(new Os.HostError('denied'))
    await using os = await open(worker(db))
    await expect(os.scope({ programs: [] }).mount()).rejects.toThrow(denied)
    await expect(os.scope({ mount: { maxBytes: 1, write: true } }).mount()).rejects.toThrow(denied)
    const child = os.scope({ mount: { maxBytes: 1, read: true } })
    expect(() => child.scope({ mount: { ...grants, maxBytes: 1 } })).toThrow(
      new Os.HostError('denied'),
    )
    expect(() => child.scope({ mount: { maxBytes: 2 } })).toThrow(new Os.HostError('limit'))
    const session = await os.scope({ permissions: {} }).mount()
    await session.execute(a)
    await expect(os.fs.readFile({ path: a.path })).rejects.toThrow(new Os.HostError('denied'))
    const limited = await child.mount()
    await expect(limited.execute(a)).rejects.toThrow(denied)
    await expect(limited.execute({ ...b, op: 'create' })).rejects.toThrow(denied)
    expect(await limited.execute(read)).toStrictEqual({ bytes: new Uint8Array([65]), revision: 1 })
    await os.close()
    await expect(limited.execute(read)).rejects.toThrow(new Mount.MountError('closed'))
  })

  test('refuses substituted identities before claim, dispatch and delivery', async () => {
    using db = new DatabaseSync(':memory:')
    const replacement = { ...binding, incarnation: 'next' }
    let current = replacement
    const journal = worker(db, (point) => {
      if (point === 'published') current = replacement
    })
    await using os = await open({ ...journal, binding: () => current })
    await expect(os.mount()).rejects.toThrow(denied)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
    current = binding
    const session = await os.mount()
    current = replacement
    await expect(session.execute(a)).rejects.toThrow(denied)
    expect(db.prepare('SELECT * FROM journal').all()).toStrictEqual([])
    current = binding
    await expect(session.execute(a)).rejects.toThrow(denied)
    current = binding
    expect(await session.execute(a)).toStrictEqual({ bytes: new Uint8Array([65]), revision: 1 })
  })
})

describe('execute', () => {
  test('creates once, conflicts even on empty files and replays the original receipt', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const session = await os.mount()
    const empty = { ...read, id: 'empty', op: 'create' } as const
    const create = { ...a, op: 'create' } as const
    const conflict = new Mount.MountError('conflict')
    expect(await session.execute(empty)).toStrictEqual({ bytes: new Uint8Array(), revision: 1 })
    await expect(session.execute(create)).rejects.toThrow(conflict)
    await expect(session.execute({ ...create, path: b.path })).rejects.toThrow(conflict)
    expect(await session.execute({ ...a, id: 'append' })).toStrictEqual({
      bytes: Uint8Array.of(65),
      revision: 2,
    })

    const peer = await os.mount()
    await expect(peer.execute({ ...create, id: 'other' })).rejects.toThrow(conflict)
    expect(await peer.execute(empty)).toStrictEqual({ bytes: new Uint8Array(), revision: 1 })
    expect(await peer.execute(read)).toStrictEqual({ bytes: Uint8Array.of(65), revision: 2 })
    expect(await peer.execute({ ...b, op: 'create' })).toStrictEqual({
      bytes: Uint8Array.of(66),
      revision: 1,
    })
    await expect(peer.execute(b)).rejects.toThrow(conflict)
  })

  test('replays a create conflict after a peer wins between intent and publication', async () => {
    const dir = Fs.mkdtempSync(Path.join(OsInfo.tmpdir(), 'zembed-mount-'))
    try {
      const path = Path.join(dir, 'worker.db')
      const create = { ...a, op: 'create' } as const
      const conflict = new Mount.MountError('conflict')
      const missing = new Mount.MountError('not-found')
      const lookup = { ...read, id: 'lookup' }
      {
        using db = new DatabaseSync(path)
        const journal = worker(db, (point, id) => {
          if (point === 'intent' && id === create.id)
            db.prepare('INSERT INTO files VALUES(?,?,1)').run(a.path, b.bytes)
        })
        await using os = await open(journal)
        const session = await os.mount()
        await expect(session.execute(lookup)).rejects.toThrow(missing)
        await expect(session.execute(create)).rejects.toThrow(conflict)
      }

      using db = new DatabaseSync(path)
      await using os = await open(worker(db))
      const session = await os.mount()
      await expect(session.execute(lookup)).rejects.toThrow(missing)
      await expect(session.execute({ ...create, path: b.path })).rejects.toThrow(conflict)
      await expect(session.execute(create)).rejects.toThrow(conflict)
      expect(await session.execute(read)).toStrictEqual({ bytes: Uint8Array.of(66), revision: 1 })
      expect(await session.execute({ ...a, id: 'append' })).toStrictEqual({
        bytes: Uint8Array.of(66, 65),
        revision: 2,
      })
    } finally {
      Fs.rmSync(dir, { force: true, recursive: true })
    }
  })

  test('requires explicit worker support before dispatch of create', async () => {
    using db = new DatabaseSync(':memory:')
    const { binding, claim, execute } = worker(db)
    await using os = await open({ binding, claim, execute })
    const session = await os.mount()
    await expect(session.bulk([a, { ...b, op: 'create' }])).rejects.toThrow(
      new Mount.MountError('unsupported'),
    )
    // @ts-expect-error A truthy flag from JavaScript does not establish support.
    await using other = await open({ binding, claim, execute, supportsCreate: 1 })
    const peer = await other.mount()
    await expect(peer.execute({ ...b, op: 'create' })).rejects.toThrow(
      new Mount.MountError('unsupported'),
    )
    const rows = db.prepare('SELECT id FROM journal').all()
    expect(rows.map((row) => row.id)).toStrictEqual(['a'])
  })

  test('requires separate listing and removal grants even for a writer', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const session = await os.mount()
    for (const field of ['list', 'remove'])
      expect(() => os.scope({ mount: { ...grants, [field]: true } })).toThrow(
        new Os.HostError('denied'),
      )
    await expect(session.execute({ ...read, op: 'list', path: '/w' })).rejects.toThrow(denied)
    await expect(session.execute({ ...read, expectedRevision: 1, op: 'remove' })).rejects.toThrow(
      denied,
    )
    expect(db.prepare('SELECT * FROM journal').all()).toStrictEqual([])
  })

  test('checks original listings and removal receipts on every delivery', async () => {
    using db = new DatabaseSync(':memory:')
    const access = { ...grants, list: true, maxBytes: 65537, remove: true }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants: access, worker: worker(db) } },
      programs: [fs()],
    })
    const session = await os.mount()
    const list = { ...read, id: 'ls', op: 'list', path: '/w' } as const
    const remove = { ...read, expectedRevision: 1, id: 'rm', op: 'remove' } as const
    const invalid = new Mount.MountError('invalid')
    const limit = new Mount.MountError('limit')
    await expect(session.execute({ ...remove, expectedRevision: 0 })).rejects.toThrow(invalid)
    await expect(session.execute({ ...list, bytes: a.bytes })).rejects.toThrow(invalid)
    await session.execute(a)
    const create = { ...a, id: 'occupied', op: 'create' } as const
    const conflict = new Mount.MountError('conflict')
    await expect(session.execute(create)).rejects.toThrow(conflict)
    const listing = await session.execute(list)
    expect(listing.bytes).toStrictEqual(Uint8Array.of(97, 10))
    expect(await session.execute(remove)).toStrictEqual({ bytes: new Uint8Array(), revision: 2 })
    expect(await session.execute(list)).toStrictEqual(listing)
    await expect(session.execute(create)).rejects.toThrow(conflict)
    expect(await session.execute({ ...create, id: 'again' })).toStrictEqual({
      bytes: Uint8Array.of(65),
      revision: 3,
    })
    await expect(session.execute({ ...remove, id: 'stale' })).rejects.toThrow(conflict)

    const damage = db.prepare('UPDATE journal SET bytes=? WHERE id=?')
    damage.run(a.bytes, remove.id)
    await expect(session.execute(remove)).rejects.toThrow(invalid)
    for (const text of ['a', '.x\n', 'a/b\n', 'b\na\n', 'a\na\n']) {
      damage.run(Buffer.from(text), list.id)
      await expect(session.execute(list)).rejects.toThrow(invalid)
    }
    damage.run(Uint8Array.of(255, 10), list.id)
    await expect(session.execute(list)).rejects.toThrow(invalid)
    const full = Buffer.from(Array.from({ length: 8192 }, (_, i) => `${1000000 + i}\n`).join(''))
    damage.run(full, list.id)
    expect((await session.execute(list)).bytes.length).toBe(65536)
    damage.run(new Uint8Array(65537), list.id)
    await expect(session.execute(list)).rejects.toThrow(limit)
    const reader = await os.scope({ mount: { list: true, maxBytes: 1, read: true } }).mount()
    await expect(reader.execute({ ...list, id: 'limited' })).rejects.toThrow(limit)
  })

  test('bounds the guard slab by UTF-8 bytes, not UTF-16 code units', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const session = await os.mount()
    const path = `/w/a${'é'.repeat(2046)}`
    await expect(session.execute({ ...a, path: `${path}x` })).rejects.toThrow(
      new Mount.MountError('limit'),
    )
    expect(await session.execute({ ...a, path })).toStrictEqual({
      bytes: new Uint8Array([65]),
      revision: 1,
    })
  })

  test('rejects invalid paths, revisions and lengths before journal access', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const session = await os.mount()
    for (const path of ['/w//x', '/w/../a', '/w/a/', '/w/./a', '/w/a\\b', '/w/a\0'])
      await expect(session.execute({ ...a, path })).rejects.toThrow(new Mount.MountError('invalid'))
    await expect(session.execute({ ...a, path: '/work/a' })).rejects.toThrow(denied)
    // @ts-expect-error Appends take no revision.
    await expect(session.execute({ ...a, expectedRevision: 1 })).rejects.toThrow(
      new Mount.MountError('invalid'),
    )
    // @ts-expect-error Create requires absence, not a sentinel revision.
    await expect(session.execute({ ...a, expectedRevision: 0, op: 'create' })).rejects.toThrow(
      new Mount.MountError('invalid'),
    )
    for (const expectedRevision of [0, -1, 1.5, 2 ** 32])
      await expect(session.execute({ ...a, expectedRevision, op: 'replace' })).rejects.toThrow(
        new Mount.MountError('invalid'),
      )
    await expect(session.execute({ ...a, bytes: new Uint8Array(33) })).rejects.toThrow(
      new Mount.MountError('limit'),
    )
    expect(db.prepare('SELECT * FROM journal').all()).toStrictEqual([])
  })

  test('rejects a damaged receipt at delivery without repeating the append', async () => {
    using db = new DatabaseSync(':memory:')
    const journal = worker(db)
    await using os = await open({
      ...journal,
      async execute(epoch, request) {
        const reply = await journal.execute(epoch, request)
        return { ...reply, bytes: new Uint8Array(33) }
      },
    })
    const session = await os.mount()
    await expect(session.execute(a)).rejects.toThrow(new Mount.MountError('limit'))
    await using resumed = await open(journal)
    const peer = await resumed.mount()
    expect(await peer.execute(a)).toStrictEqual({ bytes: new Uint8Array([65]), revision: 1 })
  })

  test('keeps exact input, fences even replay and checks replacements', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const first = await os.mount()
    const bytes = new Uint8Array([65])
    const pending = first.execute({ ...a, bytes })
    bytes[0] = 90
    expect(await pending).toStrictEqual({ bytes: new Uint8Array([65]), revision: 1 })
    const session = await os.mount()
    await expect(first.execute(a)).rejects.toThrow(new Mount.MountError('fenced'))
    const replace = { ...a, bytes, expectedRevision: 1, id: 'r', op: 'replace' } as const
    expect(await session.execute(replace)).toStrictEqual({
      bytes: new Uint8Array([90]),
      revision: 2,
    })
    for (const request of [
      { ...replace, id: 'stale' },
      { ...a, bytes },
      { ...a, path: b.path },
    ])
      await expect(session.execute(request)).rejects.toThrow(new Mount.MountError('conflict'))
    expect(await session.execute(a)).toStrictEqual({ bytes: new Uint8Array([65]), revision: 1 })
  })
})

async function recover(db: DatabaseSync, point: Point) {
  await using os = await open(worker(db))
  const peer = await os.mount()
  await peer.execute({ ...b, id: 'peer', path: a.path })
  const session = await os.mount()
  const resumed = session.bulk([a, b])
  if (point === 'intent' || point === 'staged') {
    await expect(resumed).rejects.toThrow(new Mount.MountError('uncertain'))
    await expect(session.execute({ ...b, id: 'fresh' })).rejects.toThrow(
      new Mount.MountError('uncertain'),
    )
    expect(db.prepare('SELECT * FROM files WHERE path=?').get(b.path)).toBeUndefined()
  } else {
    expect(await resumed).toStrictEqual([
      { bytes: new Uint8Array([65]), revision: 1 },
      { bytes: new Uint8Array([66]), revision: 1 },
    ])
  }
  expect(await session.execute(read)).toStrictEqual({
    bytes: new Uint8Array([65, 66]),
    revision: 2,
  })
}

describe('bulk', () => {
  test('commits the immutable prefix before reporting an oversized suffix', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await open(worker(db))
    const session = await os.scope({ mount: { ...grants, maxBytes: 2 } }).mount()
    const second = { ...b, bytes: new Uint8Array([66]), path: a.path }
    const third = { ...a, bytes: new Uint8Array([67, 68, 69]), id: 'c' }
    const pending = session.bulk([a, second, third])
    second.bytes[0] = 90
    await expect(pending).rejects.toThrow(new Mount.MountError('limit'))
    expect(await session.execute(read)).toStrictEqual({
      bytes: new Uint8Array([65, 66]),
      revision: 2,
    })
  })

  for (const point of ['before', 'intent', 'staged', 'published'] as const) {
    test(`simulates loss at ${point}`, async () => {
      using db = new DatabaseSync(':memory:')
      const journal = worker(db, (stage, id) => {
        if (stage === point && id === 'b') throw new Mount.MountError('unavailable')
      })
      await using os = await open(journal)
      const session = await os.mount()
      await expect(session.bulk([a, b])).rejects.toThrow(new Mount.MountError('unavailable'))
      await recover(db, point)
    })

    test(`recovers SQLite after SIGKILL at ${point}`, async () => {
      const dir = Fs.mkdtempSync(Path.join(OsInfo.tmpdir(), 'zembed-mount-'))
      try {
        const path = Path.join(dir, 'worker.db')
        const child = Child.spawnSync(
          process.execPath,
          ['--import', './scripts/resolve.ts', 'test/Crash.ts', path, point],
          {
            cwd: Path.resolve(import.meta.dirname, '..'),
            encoding: 'utf8',
            // Raw Node offsets differ from Vitest's transformed modules. Isolate crash artifacts.
            env: { NODE_V8_COVERAGE: process.env.NODE_V8_COVERAGE ? dir : '' },
            timeout: 5000,
          },
        )
        expect(child.signal, child.stderr).toBe('SIGKILL')
        using db = new DatabaseSync(path)
        await recover(db, point)
      } finally {
        Fs.rmSync(dir, { force: true, recursive: true })
      }
    })
  }
})
