/** Exercise the embedded shell through owners and views of the private machine. @module */
import { DatabaseSync } from 'node:sqlite'
import { Recovery } from 'zembed'
import { Mount, Os } from 'zembed/lite'
import { fs, python, sh } from 'zembed/programs'
import { binding, worker } from '../examples/worker.js'

const denied = new Os.HostError('denied')
const grants = { maxBytes: 32, read: true, write: true }
const unsupported = new Os.HostError('unsupported')

describe('advance', () => {
  test('publishes before dispatch and reads a terminal head without another claim or save', async () => {
    using db = new DatabaseSync(':memory:')
    const mounts = { '/w': { binding, grants, worker: worker(db) } }
    const store = Recovery.sqlite(db)
    const options = { job: 'script', source: 'printf AB >> /w/log; cat /w/log', store }
    const limits = { fuel: 100_000, memoryBytes: 8 << 20 }
    await using os = await Os.create({ mounts, programs: [fs(), sh()] })
    const view = os.scope({ limits, programs: ['sh', 'fs', 'printf', 'cat'] })
    expect(await view.sh.advance(options)).toBeUndefined()
    const narrow = view.scope({ limits: { pipeBytes: 128 } })
    await expect(narrow.sh.advance(options)).rejects.toThrow(denied)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
    expect(await store.load(options.job)).not.toBeNull()
    await os.close()

    await using next = await Os.create({ mounts, programs: [fs(), sh()] })
    const resumed = next.scope({ limits, programs: ['cat', 'printf', 'fs', 'sh'] })
    const expected = { exitCode: 0, stderr: new Uint8Array(), stdout: Uint8Array.of(65, 66) }
    let result
    for (let step = 0; step < 16 && !result; step++) result = await resumed.sh.advance(options)
    expect(result).toStrictEqual(expected)
    const terminal = await store.load(options.job)
    expect(await resumed.sh.advance(options)).toStrictEqual(expected)
    expect(await store.load(options.job)).toStrictEqual(terminal)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(2)
  })

  test('requires explicit shell, file and mount grants and rejects empty stored heads', async () => {
    using db = new DatabaseSync(':memory:')
    const mounts = { '/w': { binding, grants, worker: worker(db) } }
    await using os = await Os.create({ mounts, programs: [fs(), sh()] })
    const store = Recovery.memory()
    const options = { job: 'script', source: 'printf A', store }
    await expect(os.sh.advance(options)).rejects.toThrow(denied)
    for (const programs of [
      ['fs', 'printf'],
      ['sh', 'printf'],
    ]) {
      await expect(os.scope({ programs }).sh.advance(options)).rejects.toThrow(denied)
    }
    const programs = ['sh', 'printf', 'fs']
    const revoked = os.scope({ mount: { maxBytes: 32 }, programs })
    await expect(revoked.sh.advance(options)).rejects.toThrow(denied)
    await using bare = await Os.create({ programs: [fs(), sh()] })
    await expect(bare.scope({ programs }).sh.advance(options)).rejects.toThrow(denied)
    await store.compareExchange({ expected: null, head: new Uint8Array(), id: options.job })
    await expect(os.scope({ programs }).sh.advance(options)).rejects.toThrow(
      new Os.HostError('invalid'),
    )
  })
})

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
  test('distinguishes missing Python from a denial before any prefix runs', async () => {
    const files = { '/work/log': 'B' }
    await using bare = await Os.create({ files, programs: [fs(), sh()] })
    await using os = await Os.create({ files, programs: [fs(), sh(), python()] })
    const view = os.scope({ programs: ['fs', 'sh', 'printf'] })
    for (const name of ['python', 'python3']) {
      const source = `printf A >> log; ${name} -c 'print(42)'`
      expect(await bare.sh.inspect({ source })).toStrictEqual({
        commands: ['printf', name],
        missing: [name],
        reasons: [{ code: 'missing', offset: 17 }],
        supported: false,
      })
      expect(await view.sh.inspect({ source })).toStrictEqual({
        commands: ['printf', name],
        missing: [],
        reasons: [{ code: 'denied', offset: 17 }],
        supported: false,
      })
      await expect(bare.sh.exec({ source })).rejects.toThrow(unsupported)
      await expect(view.sh.exec({ source })).rejects.toThrow(denied)
    }
    expect((await bare.fs.readText({ path: 'log' })).text).toBe('B')
    expect((await os.fs.readText({ path: 'log' })).text).toBe('B')
  })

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
  test('passes quoted argv and both UTF-8 streams through Python list branches', async () => {
    await using os = await Os.create({ programs: [sh(), python()] })
    const view = os.scope({ programs: ['sh', 'py'] })
    const source = `python -c 'import sys
sys.exit(1)' && python -c 'print(0)' || python3 -c 'import sys
print(sys.argv[1])
print("é", file=sys.stderr)
sys.exit(7)' 'two café words'`
    expect(await view.sh.exec({ source })).toStrictEqual({
      exitCode: 7,
      stderr: new TextEncoder().encode('é\n'),
      stdout: new TextEncoder().encode('two café words\n'),
    })
  })

  test('debits the interpreter grant and both streams before the next stage', async () => {
    await using os = await Os.create({ programs: [sh(), python()] })
    // After source, 400 units cover Python (200), two stages (2) and 198 output bytes.
    const tail = 'a'.repeat(194)
    const source = `python -c 'import sys
print(1)
print(2, file=sys.stderr)'; printf ${tail}`
    const exact = os.scope({ limits: { fuel: source.length + 400 } })
    expect(await exact.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new TextEncoder().encode('2\n'),
      stdout: new TextEncoder().encode(`1\n${tail}`),
    })
    const short = os.scope({ limits: { fuel: source.length + 398 } })
    await expect(short.sh.exec({ source })).rejects.toThrow(new Os.HostError('limit'))
  })

  test('resumes once after private Python I/O while another call uses the volume', async () => {
    await using os = await Os.create({
      files: { '/work/sub/log': '' },
      programs: [fs(), sh(), python()],
    })
    const view = os.scope({
      cwd: '/work/sub',
      permissions: { read: ['/work/sub'], write: ['/work/sub'] },
    })
    const source = `printf A >> log
python -c 'open("log", "a").write(open("log").read())'
cat log`
    const pending = view.sh.exec({ source })
    await view.fs.appendFile({ data: 'B', path: 'log' })
    expect(await pending).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('ABAB'),
    })
    expect((await view.fs.readText({ path: 'log' })).text).toBe('ABAB')
    const changes = 'touch log; cp log b; mv b c; truncate -s 0 log; cat c log'
    expect((await view.sh.exec({ source: changes })).stdout).toStrictEqual(
      new TextEncoder().encode('ABAB'),
    )
  })

  test('rejects Python redirects and pipelines before the first write', async () => {
    await using os = await Os.create({
      files: { '/work/log': 'A' },
      programs: [fs(), sh(), python()],
    })
    for (const command of ['python | cat', 'printf C | python3', 'python > log', 'python3 < log']) {
      const source = `printf B >> log; ${command}`
      await expect(os.sh.exec({ source })).rejects.toThrow(unsupported)
    }
    expect((await os.fs.readText({ path: 'log' })).text).toBe('A')
  })

  test('bounds Python fuel and memory and releases waits after oversized reads', async () => {
    await using os = await Os.create({
      files: { '/work/large': 'A'.repeat((256 << 10) - 32) },
      programs: [fs(), sh(), python()],
    })
    const source = `python -c 'print(sum(range(1000)))'`
    const small = os.scope({ limits: { memoryBytes: (5 << 20) - 1 } })
    const limit = new Os.HostError('limit')
    await expect(small.sh.exec({ source })).rejects.toThrow(limit)

    // A single-digit id leaves 32 bytes for framing in the 256 KiB reply.
    const read = `python -c 'open("large").read()' || printf guest`
    expect((await os.sh.exec({ source: read })).stdout).toStrictEqual(
      new TextEncoder().encode('guest'),
    )
    await os.fs.appendFile({ data: 'A', path: 'large' })
    await expect(os.sh.exec({ source: read })).rejects.toThrow(limit)
    await os.fs.appendFile({ data: 'A'.repeat(32), path: 'large' })
    // A leaked wait would exhaust the eight shell slots before the next call.
    for (let i = 0; i < 8; i++) await expect(os.sh.exec({ source: read })).rejects.toThrow(limit)
    const view = os.scope({ limits: { fuel: 512 } })
    expect(await view.sh.exec({ source })).toStrictEqual({
      exitCode: 1,
      stderr: new TextEncoder().encode('LimitExceeded\n'),
      stdout: new Uint8Array(),
    })
    expect(await os.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('499500\n'),
    })
  })

  test('shares one claim across Python file waits and shell redirects', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      files: { '/work/log': 'B' },
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), sh(), python()],
    })
    const source = `printf A >> /w/a
python -c 'open("/w/a", "a").write(open("/work/log").read())
print(open("/w/a").read())'
python3 -c 'open("/w/a", "w").write("C")'
cat /w/a`
    expect(await os.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('AB\nC'),
    })
    expect(await os.py.exec({ source: 'print(open("/w/a").read())' })).toStrictEqual({
      code: 1,
      stderr: 'PermissionError\n',
      stdout: '',
    })
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(1)
    // The shell appends A. Python opens for append, appends B, truncates and appends C.
    expect(db.prepare('SELECT revision FROM files').get()?.revision).toBe(5)
    expect(db.prepare('SELECT count(*) AS n FROM journal').get()?.n).toBe(8)
  })

  test('admits a literal mounted script without opening it during inspection', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), sh(), python()],
    })
    const source = `printf 'print(42)' >> /w/task.py; python3 /w/task.py`
    expect((await os.sh.inspect({ source })).supported).toBe(true)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)
    expect(await os.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('42\n'),
    })
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(1)
  })

  test('denies invalid Python waits before a claim and distinguishes missing from create', async () => {
    using db = new DatabaseSync(':memory:')
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: worker(db) } },
      programs: [fs(), sh(), python()],
    })
    const reader = os.scope({ mount: { maxBytes: 32, read: true } })
    const permission = {
      exitCode: 1,
      stderr: new TextEncoder().encode('PermissionError\n'),
      stdout: new Uint8Array(),
    }
    const source = `python -c 'open("/w/a", "w").write("C")'`
    expect(await reader.sh.exec({ source })).toStrictEqual(permission)
    for (const path of ['/w', '/w/', '/w/../a', '/w//a']) {
      const read = `python -c 'print(open("${path}").read())'`
      expect(await os.sh.exec({ source: read })).toStrictEqual(permission)
    }
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)

    const read = `python -c 'print(open("/w/a").read())'`
    expect(await reader.sh.exec({ source: read })).toStrictEqual({
      exitCode: 1,
      stderr: new TextEncoder().encode('FileNotFoundError\n'),
      stdout: new Uint8Array(),
    })
    expect(db.prepare('SELECT * FROM files').all()).toStrictEqual([])
    expect(await os.sh.exec({ source: `${source}; cat /w/a` })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: Uint8Array.of(67),
    })
    const rows = db.prepare(`SELECT json_extract(input, '$[1]') AS op FROM journal
      WHERE revision > 0 ORDER BY rowid`)
    expect(rows.all().map((row) => row.op)).toStrictEqual(['create', 'append', 'read'])
  })

  test('stops before the shell suffix when a worker lacks create support', async () => {
    using db = new DatabaseSync(':memory:')
    const journal = worker(db)
    const calls: string[] = []
    const legacy: Mount.Worker = {
      binding: journal.binding,
      claim: journal.claim,
      execute(epoch, request) {
        calls.push(request.op)
        return journal.execute(epoch, request)
      },
    }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: legacy } },
      programs: [fs(), sh(), python()],
    })
    const source = `python -c 'open("/w/a", "w").write("C")'; printf D >> /w/b`
    await expect(os.sh.exec({ source })).rejects.toThrow(new Mount.MountError('unsupported'))
    expect(calls).toStrictEqual(['read'])
    expect(db.prepare('SELECT * FROM files').all()).toStrictEqual([])
  })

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
      programs: [fs(), sh(), python()],
    })
    const options = {
      source: `printf A >> /w/a; cat /w/a; python -c 'print(42)'; printf B > /w/a; cat /w/a`,
    }
    await os.sh.inspect(options)
    await os.sh.exec({ source: `python -c 'print(1)'` })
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
      stdout: new TextEncoder().encode('A42\nB'),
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
        if (request.op === 'append' && request.bytes[0] === 67)
          return { ...reply, bytes: Uint8Array.of(67, 66) }
        return reply
      },
    }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: adapter } },
      programs: [fs(), sh(), python()],
    })
    const source = 'x=A >> /w/a; '.repeat(24) + 'printf %s "$x" >> /w/a; cat /w/a'
    expect((await os.sh.exec({ source })).stdout).toStrictEqual(Uint8Array.of(65))
    await expect(os.sh.exec({ source: 'printf B > /w/a; printf C >> /w/a' })).rejects.toThrow(
      new Mount.MountError('invalid'),
    )
    expect((await os.sh.exec({ source: 'cat /w/a' })).stdout).toStrictEqual(Uint8Array.of(66))
    const append = `python -c 'open("/w/a", "a").write("C")'; printf D >> /w/a`
    await expect(os.sh.exec({ source: append })).rejects.toThrow(new Mount.MountError('invalid'))
    expect((await os.sh.exec({ source: 'cat /w/a' })).stdout).toStrictEqual(Uint8Array.of(66, 67))
  })

  test('lists direct visible names and removes only the observed file', async () => {
    using db = new DatabaseSync(':memory:')
    const access = { ...grants, list: true, remove: true }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants: access, worker: worker(db) } },
      programs: [fs(), sh()],
    })
    const writer = os.scope({ mount: grants })
    for (const source of ['ls /w', 'rm -f /w/z'])
      await expect(writer.sh.exec({ source })).rejects.toThrow(denied)
    const reader = os.scope({ mount: { ...access, write: false } })
    await expect(reader.sh.exec({ source: 'rm -f /w/z' })).rejects.toThrow(denied)
    expect(db.prepare('SELECT epoch FROM owner').get()?.epoch).toBe(0)

    const source = [
      'printf a >> /w/z',
      'printf b >> /w/z',
      'printf c >> /w/.hidden',
      'printf d >> /w/dir/é',
      'printf e >> /w/dir/a',
      'ls /w',
      'rm -f /w/z',
      'rm -f /w/z',
      'ls /w',
    ].join('; ')
    expect(await os.sh.exec({ source })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('dir\nz\ndir\n'),
    })
    expect(await reader.sh.exec({ source: 'ls /w/dir' })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new TextEncoder().encode('a\né\n'),
    })
  })

  test('propagates a file loss between lookup and removal', async () => {
    using db = new DatabaseSync(':memory:')
    const access = { ...grants, remove: true }
    const journal = worker(db, (point, id) => {
      if (point !== 'published') return
      const row = db
        .prepare("SELECT json_extract(input,'$[1]') AS op FROM journal WHERE id=?")
        .get(id)
      if (row?.op === 'read') db.exec('UPDATE files SET bytes=NULL')
    })
    await using os = await Os.create({
      mounts: { '/w': { binding, grants: access, worker: journal } },
      programs: [fs(), sh()],
    })
    const source = 'printf A >> /w/a; rm -f /w/a'
    await expect(os.sh.exec({ source })).rejects.toThrow(new Mount.MountError('not-found'))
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
    const result = await os.sh.exec({ source: 'printf B > /w/a; cat /w/a' })
    expect(result.stdout).toStrictEqual(Uint8Array.of(66))
  })

  test('preserves a peer creation between a missing lookup and redirect', async () => {
    using db = new DatabaseSync(':memory:')
    const journal = worker(db)
    const adapter: Mount.Worker = {
      ...journal,
      async execute(epoch, request) {
        if (request.op === 'create')
          await journal.execute(epoch, {
            bytes: Uint8Array.of(66),
            id: 'peer',
            op: 'append',
            path: request.path,
          })
        return journal.execute(epoch, request)
      },
    }
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: adapter } },
      programs: [fs(), sh()],
    })
    await expect(os.sh.exec({ source: 'printf A > /w/a; printf C >> /w/a' })).rejects.toThrow(
      new Mount.MountError('conflict'),
    )
    expect((await os.sh.exec({ source: 'cat /w/a' })).stdout).toStrictEqual(Uint8Array.of(66))
  })

  test.each([
    { first: 'printf A >> /w/a', stop: 1 },
    { first: `python -c 'open("/w/a", "a").write("A")'`, stop: 2 },
  ])('drops the continuation on a lost reply from $first without retry', async (scenario) => {
    using db = new DatabaseSync(':memory:')
    const lost = new Mount.MountError('unavailable')
    let deliveries = 0
    const journal = worker(db, (point) => {
      if (point === 'before') deliveries++
      if (point === 'published' && deliveries === scenario.stop) throw lost
    })
    await using os = await Os.create({
      mounts: { '/w': { binding, grants, worker: journal } },
      programs: [fs(), sh(), python()],
    })
    const source = `${scenario.first}; printf B >> /w/a`
    await expect(os.sh.exec({ source })).rejects.toBe(lost)
    expect(deliveries).toBe(scenario.stop)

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
