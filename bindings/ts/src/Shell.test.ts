/** Exercise the embedded shell through owners and views of the private machine. @module */
import { DatabaseSync } from 'node:sqlite'
import { Mount, Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'
import { binding, worker } from '../examples/worker.js'

const denied = new Os.HostError('denied')
const grants = { maxBytes: 32, read: true, write: true }
const unsupported = new Os.HostError('unsupported')

describe('create', () => {
  test('rejects duplicate registration and closes all views', async () => {
    await using owner = await Os.create({ programs: [sh(), fs()] })
    const view = owner.scope({ programs: ['sh', 'printf'] })
    expect(view.capabilities).toStrictEqual({
      commands: ['printf'],
      hostTools: [],
      languages: ['sh'],
      net: { hosts: [], methods: [] },
    })
    await expect(view.sh.exec({ source: 'printf A > log' })).rejects.toThrow(denied)
    await owner.close()
    await expect(view.sh.exec({ source: 'printf A' })).rejects.toThrow(new Os.HostError('closed'))
    // @ts-expect-error Check duplicate registration from untyped callers.
    await expect(Os.create({ programs: [sh(), sh()] })).rejects.toThrow(unsupported)
  })
})

describe('inspect', () => {
  test('reports a late missing command without opening the earlier redirection', async () => {
    await using os = await Os.create({ files: { '/work/log': 'B' }, programs: [fs(), sh()] })
    const source = 'printf A >> log; cargo build'
    expect(await os.sh.inspect({ source })).toStrictEqual({
      commands: ['printf', 'cargo'],
      missing: ['cargo'],
      reasons: [{ code: 'missing', offset: 17 }],
      supported: false,
    })
    expect((await os.fs.readText({ path: 'log' })).text).toBe('B')
    await expect(os.sh.exec({ source })).rejects.toThrow(unsupported)
    expect((await os.fs.readText({ path: 'log' })).text).toBe('B')
  })

  test('walks nested calls and rejects malformed text', async () => {
    await using os = await Os.create({ programs: [sh()] })
    expect('fs' in os).toBe(false)
    expect('js' in os).toBe(false)
    await expect(os.sh.exec({ source: 'cargo; ls .' })).rejects.toThrow(denied)
    for (const source of [
      'echo "$(cargo build)"',
      'timeout 5 cargo build',
      "sh -c 'cargo build'",
    ]) {
      const result = await os.sh.inspect({ source })
      expect(result.commands).toContain('cargo')
      expect(result.missing).toContain('cargo')
      expect(result.supported).toBe(false)
    }
    await expect(os.sh.inspect({ source: "echo '" })).rejects.toThrow(new Os.HostError('syntax'))
    await expect(os.sh.inspect({ source: 'echo \0' })).rejects.toThrow(
      new Os.HostError('invalid-text'),
    )
    await expect(os.sh.inspect({ source: '\ud800' })).rejects.toThrow(
      new Os.HostError('invalid-text'),
    )
  })
})

describe('scope', () => {
  test('retains only the selected utilities and inherits lower ceilings', async () => {
    await using os = await Os.create({ programs: [sh()] })
    const selected = ['sh', 'printf']
    const view = os.scope({ programs: selected }).scope({ tools: [] })
    selected.push('cat')
    expect(() => os.scope({ programs: ['sh', 'cargo'] })).toThrow(denied)
    expect(() => view.scope({ programs: ['sh', 'cat'] })).toThrow(denied)
    expect(await view.sh.exec({ source: 'printf A' })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new Uint8Array([65]),
    })
    const bare = view.scope({ programs: ['sh'] })
    expect(await bare.sh.inspect({ source: 'printf A' })).toStrictEqual({
      commands: ['printf'],
      missing: [],
      reasons: [{ code: 'denied', offset: 0 }],
      supported: false,
    })
    await expect(bare.sh.exec({ source: 'printf A' })).rejects.toThrow(denied)
    await expect(view.scope({ programs: [] }).sh.inspect({ source: 'printf A' })).rejects.toThrow(
      denied,
    )
    const tiny = view.scope({ limits: { fuel: 1, memoryBytes: 2 << 20 } })
    expect(() => tiny.scope({ limits: { memoryBytes: 3 << 20 } })).toThrow(
      new Os.HostError('limit'),
    )
    await expect(tiny.sh.exec({ source: 'printf A' })).rejects.toThrow(new Os.HostError('limit'))
  })
})

describe('exec', () => {
  test('resumes the original script on one claim after a deferred worker reply', async () => {
    using db = new DatabaseSync(':memory:')
    const journal = worker(db)
    const published = Promise.withResolvers<void>()
    const release = Promise.withResolvers<void>()
    const adapter: Mount.Worker = {
      ...journal,
      async execute(epoch, request) {
        const reply = await journal.execute(epoch, request)
        if (request.op === 'append') {
          published.resolve()
          await release.promise
        }
        return reply
      },
    }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: adapter } },
      programs: [fs(), sh()],
    })
    const options = { source: 'printf A >> /w/a; cat /w/a; printf B > /w/a; cat /w/a' }
    await os.sh.inspect(options)
    await os.sh.exec({ source: 'printf private' })
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)

    const pending = os.sh.exec(options)
    options.source = 'printf wrong >> /w/a'
    try {
      expect(await Promise.race([published.promise, pending])).toBeUndefined()
      expect(db.prepare('SELECT revision FROM files').get()?.revision).toBe(1)
    } finally {
      release.resolve()
    }
    expect(await pending).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: Uint8Array.of(65, 66),
    })
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(1)
    expect(db.prepare('SELECT count(*) AS n FROM journal').get()?.n).toBe(5)
  })

  test('retains assignments across redirects and stops on a contradictory receipt', async () => {
    using db = new DatabaseSync(':memory:')
    const journal = worker(db)
    const adapter: Mount.Worker = {
      ...journal,
      async execute(epoch, request) {
        const reply = await journal.execute(epoch, request)
        if (request.op === 'replace') return { ...reply, bytes: new Uint8Array() }
        return reply
      },
    }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: adapter } },
      programs: [fs(), sh()],
    })
    const source = 'x=A >> /w/a; '.repeat(24) + 'printf %s "$x" >> /w/a; cat /w/a'
    expect((await os.sh.exec({ source })).stdout).toStrictEqual(Uint8Array.of(65))
    await expect(os.sh.exec({ source: 'printf B > /w/a; printf C >> /w/a' })).rejects.toThrow(
      new Mount.MountError('invalid'),
    )
    expect((await os.sh.exec({ source: 'cat /w/a' })).stdout).toStrictEqual(Uint8Array.of(66))
  })

  test('denies a read-only write before a claim or a worker effect', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), sh()],
    })
    const reader = os.scope({ mount: { maxBytes: 32, read: true } })
    await expect(reader.sh.exec({ source: 'printf A >> /w/a' })).rejects.toThrow(denied)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
    expect(db.prepare('SELECT * FROM journal').all()).toStrictEqual([])
    await expect(os.sh.exec({ source: 'printf B > /w/a' })).rejects.toThrow(
      new Mount.MountError('not-found'),
    )
    expect(db.prepare('SELECT * FROM files').all()).toStrictEqual([])
  })

  test('drops the continuation on a lost reply without retry or later writes', async () => {
    using db = new DatabaseSync(':memory:')
    const lost = new Mount.MountError('unavailable')
    let deliveries = 0
    const journal = worker(db, (point) => {
      if (point === 'before') deliveries++
      if (point === 'published' && deliveries === 1) throw lost
    })
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: journal } },
      programs: [fs(), sh()],
    })
    const source = 'printf A >> /w/a; printf B >> /w/a'
    await expect(os.sh.exec({ source })).rejects.toBe(lost)
    expect(deliveries).toBe(1)

    const reader = os.scope({ mount: { maxBytes: 32, read: true } })
    expect(await reader.sh.exec({ source: 'cat /w/a' })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: Uint8Array.of(65),
    })
    expect(db.prepare('SELECT writable FROM owner').get()?.writable).toBe(0)
  })

  test('checks file grants before dispatch and shares private names with filters', async () => {
    await using os = await Os.create({ files: { '/work/data': '31\n2\n' }, programs: [fs(), sh()] })
    const programs = ['sh', 'sort', 'ls', 'rm', 'cat']
    const restricted = os.scope({ programs })
    await expect(restricted.sh.exec({ source: 'cargo; sort data' })).rejects.toThrow(denied)
    const view = os.scope({ programs: ['fs', ...programs] })
    const source = 'ls .; sort -n data | cat; rm -f data; ls .'
    expect(await view.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('data\n2\n31\n'),
    })
  })

  test('connects the pipeline before applying each stage’s redirections', async () => {
    await using os = await Os.create({ programs: [fs(), sh()] })
    const view = os.scope({ programs: ['fs', 'sh', 'printf', 'cat'] })
    const source = 'printf A | cat > log; printf B > other | cat'
    expect(await view.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new Uint8Array(),
    })
    expect((await os.fs.readText({ path: 'log' })).text).toBe('A')
    expect((await os.fs.readText({ path: 'other' })).text).toBe('B')
  })

  test('copies opaque bytes across calls and preserves a nonzero exit status', async () => {
    await using os = await Os.create({
      files: { '/work/raw': new Uint8Array([0, 255]) },
      programs: [fs(), sh()],
    })
    const view = os.scope({ programs: ['fs', 'sh', 'cat', 'exit'] })
    const result = await view.sh.exec({ source: 'cat raw; exit 7' })
    await os.sh.exec({ source: 'printf A' })
    expect(result).toStrictEqual({
      exitCode: 7,
      stderr: new Uint8Array(),
      stdout: new Uint8Array([0, 255]),
    })
  })

  test('uses the same private files, directory and path grants as direct reads', async () => {
    await using os = await Os.create({
      files: { '/work/src/log': 'B', '/work/other': 'C' },
      programs: [sh(), fs()],
    })
    const view = os.scope({
      cwd: '/work/src',
      permissions: { read: ['/work/src'], write: ['/work/src/log'] },
    })
    const { file } = await view.fs.readText({ path: 'log' })
    const result = await view.sh.exec({ source: 'printf A >> log; cat log' })
    expect((await view.fs.readText({ path: 'log' })).text).toBe('BA')
    expect(result).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new Uint8Array([66, 65]),
    })
    expect(await view.fs.edit({ file, oldText: 'B', newText: 'C' })).toStrictEqual({
      status: 'conflict',
    })
    await expect(view.sh.exec({ source: 'cat /work/other' })).rejects.toThrow(denied)
    await expect(view.sh.exec({ source: 'printf D >> /work/other' })).rejects.toThrow(denied)
    expect((await os.fs.readText({ path: 'other' })).text).toBe('C')
  })

  test('never opens host files or executes host programs', async () => {
    await using os = await Os.create({ programs: [fs(), sh()] })
    expect(await os.sh.exec({ source: 'env' })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new Uint8Array(),
    })
    await expect(os.sh.exec({ source: 'cat /etc/hosts' })).rejects.toThrow(denied)
    await expect(os.sh.exec({ source: '/bin/echo A' })).rejects.toThrow(unsupported)
    // @ts-expect-error No environment or callback may cross the shell boundary.
    await expect(os.sh.exec({ source: 'printf A', env: {} })).rejects.toThrow(unsupported)
  })
})
