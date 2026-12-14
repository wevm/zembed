/** Drive real cooperative jobs through both public entrypoints. @module */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs'
import * as System from 'node:os'
import * as Path from 'node:path'
import * as Timers from 'node:timers/promises'
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { command, fs, sh } from 'zembed/programs'

const empty = { stderr: new Uint8Array(), stdout: new Uint8Array(), truncated: false }
const cat = command({
  name: 'cat',
  run(ctx) {
    if (ctx.state[65535] === 0) {
      ctx.state[65535] = 1
      return { size: 1, type: 'read' }
    }
    if (ctx.eof) return { code: Number(ctx.args[0] ?? 0), type: 'exit' }
    ctx.state[65535] = 0
    return { bytes: ctx.input, type: 'stdout' }
  },
})
const pipe = command({
  name: 'pipe',
  run(ctx) {
    if (!ctx.initial) return { code: ctx.code, type: 'exit' }
    return { commands: [{ name: 'cat' }, { args: ['7'], name: 'cat' }], type: 'pipeline' }
  },
})

describe('command', () => {
  test('rejects empty, duplicate and reserved names', async () => {
    const error = new Os.HostError('unsupported')
    expect(() => command({ ...cat, name: '' })).toThrow(error)
    await expect(Lite.create({ programs: [cat, cat] })).rejects.toThrow(error)
    await expect(Lite.create({ programs: [cat, sh()] })).rejects.toThrow(error)
    const exit = command({ ...cat, name: 'exit' })
    await expect(Lite.create({ programs: [sh(), exit] })).rejects.toThrow(error)
    await expect(Lite.create({ programs: [command({ ...cat, name: 'fs' })] })).rejects.toThrow(
      error,
    )
  })

  test('captures registrations and never grants a guest tool', async () => {
    const programs = [cat]
    const owner = Os.create({ programs })
    programs[0] = pipe
    await using os = await owner
    expect(os.capabilities).toStrictEqual({
      commands: ['cat'],
      hostTools: [],
      languages: ['js'],
      net: { hosts: [], methods: [] },
    })
    expect(await os.js.exec({ source: 'await tools.cat()' })).toStrictEqual({
      output: [],
      reason: 'permission-denied',
      status: 'failed',
    })
    await expect(os.command.exec({ name: 'pipe' })).rejects.toThrow(new Os.HostError('not-found'))
    await expect(os.command.exec({ name: 'sh' })).rejects.toThrow(new Os.HostError('not-found'))
  })
})

describe('spawn', () => {
  test('runs the shell without the scheduler and retries direct admission after installation', () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(System.tmpdir(), 'jobs-'))
    const root = Path.join(import.meta.dirname, '..')
    const file = 'src/internal/zembed-jobs.wasm'
    Fs.copyFileSync(Path.join(root, 'package.json'), Path.join(dir.path, 'package.json'))
    Fs.cpSync(Path.join(root, 'src'), Path.join(dir.path, 'src'), {
      filter: (path) => !path.endsWith('.wasm') || path.endsWith('zembed-sh.wasm'),
      recursive: true,
    })
    Fs.copyFileSync(Path.join(root, 'test/Jobs.ts'), Path.join(dir.path, 'Jobs.ts'))
    Child.execFileSync(
      process.execPath,
      ['--import', Path.join(root, 'scripts/resolve.ts'), 'Jobs.ts', Path.join(root, file)],
      { cwd: dir.path, timeout: 10000 },
    )
  })

  test('closing an idle owner revokes its views without closing a peer', async () => {
    await using idle = await Lite.create({ programs: [cat] })
    await using peer = await Lite.create({ programs: [cat] })
    const view = idle.scope({ programs: ['cat'] })
    const input = { name: 'cat' }
    const job = peer.command.spawn(input)
    await idle.close()
    expect(() => view.command.spawn(input)).toThrow(new Os.HostError('closed'))
    expect(await job.wait()).toStrictEqual({ ...empty, code: 0, fuel: 2, status: 'exited' })
  })

  test('narrows clock access and the timer ceiling independently', async () => {
    const denied = new Os.HostError('denied')
    const limit = new Os.HostError('limit')
    const sleep = { args: ['0.001'], name: 'sleep' }
    await using bare = await Lite.create({ programs: [sh()] })
    expect(() => bare.command.spawn(sleep)).toThrow(denied)
    expect(() => bare.scope({ permissions: { clock: true } })).toThrow(denied)
    for (const timerMs of [-1, 0.5, 86_400_001])
      await expect(Lite.create({ limits: { timerMs }, programs: [sh()] })).rejects.toThrow(limit)
    await expect(
      // @ts-expect-error Reject truthy non-booleans from untyped callers.
      Lite.create({ permissions: { clock: 1 }, programs: [sh()] }),
    ).rejects.toThrow(new Os.HostError('unsupported'))

    await using os = await Os.create({ permissions: { clock: true }, programs: [sh()] })
    const narrow = os.scope({ limits: { timerMs: 1 }, programs: ['sleep'] }).scope({})
    // A positive sleep yields once and exits on the next poll. Zero exits immediately.
    const exited = { ...empty, code: 0, status: 'exited' }
    expect(await narrow.command.exec(sleep)).toStrictEqual({ ...exited, fuel: 2 })
    const zero = narrow.scope({ limits: { timerMs: 0 } })
    expect(await zero.command.exec({ args: ['0'], name: 'sleep' })).toStrictEqual({
      ...exited,
      fuel: 1,
    })
    expect(() => zero.command.spawn(sleep)).toThrow(limit)
    expect(() => zero.scope({ limits: { timerMs: 1 } })).toThrow(limit)
    for (const permissions of [{}, { clock: false }, { net: [] }]) {
      const restricted = narrow.scope({ permissions })
      expect(() => restricted.command.spawn(sleep)).toThrow(denied)
      expect(() => restricted.scope({ permissions: { clock: true } })).toThrow(denied)
    }
  })

  test('interrupts a pending timer on cancellation or owner close', async () => {
    await using os = await Lite.create({ permissions: { clock: true }, programs: [sh()] })
    const sleep = { args: ['1d'], name: 'sleep' }
    const job = os.command.spawn(sleep)
    const waiting = job.wait()
    const other = os.command.exec(sleep)
    await Timers.scheduler.yield()
    const cancelled = { ...empty, fuel: 1, status: 'cancelled' }
    expect(await job.cancel()).toStrictEqual(cancelled)
    expect(await waiting).toStrictEqual(cancelled)
    await os.close()
    expect(await other).toStrictEqual(cancelled)
  })

  test('checks utility names and argument modes before dispatch', async () => {
    await using os = await Lite.create({ programs: [sh()] })
    const reader = os.scope({ programs: ['cat'] })
    expect(reader.capabilities).toStrictEqual({
      commands: ['cat'],
      hostTools: [],
      languages: [],
      net: { hosts: [], methods: [] },
    })
    const denied = new Os.HostError('denied')
    expect(() => reader.scope({ programs: ['tee'] })).toThrow(denied)
    expect(() => reader.command.spawn({ name: 'sort' })).toThrow(denied)
    await expect(reader.sh.exec({ source: 'cat data' })).rejects.toThrow(denied)
    for (const name of ['sh', 'exit', '/bin/cat', 'install'])
      expect(() => os.command.spawn({ name })).toThrow(new Os.HostError('not-found'))
    for (const input of [
      { args: ['-n'], name: 'cat' },
      { args: ['x', 'y'], name: 'cat' },
      { args: ['-a'], name: 'ls' },
      { args: ['x'], name: 'mv' },
      { args: ['x'], name: 'rm' },
      { args: ['-a'], name: 'tee' },
      { args: ['x', 'y'], name: 'tee' },
    ])
      expect(() => os.command.spawn(input)).toThrow(new Os.HostError('unsupported'))
  })

  test('keeps binary jobs within the named grant and fuel ceiling', async () => {
    await using os = await Lite.create({ programs: [sh()] })
    const bounded = os.scope({ limits: { fuel: 7 } })
    const digest = 'c933d2fe5a3675b959c287c271739ac2db888cc8c0d68c1c5b58ac5b80f5d735  -\n'
    const stdin = Uint8Array.of(255, 0, 10)

    for (const [name, other, output] of [
      ['base64', 'sha256sum', '/wAK\n'],
      ['sha256sum', 'base64', digest],
    ] as const) {
      const view = bounded.scope({ programs: [name] })
      expect(await view.command.exec({ name, stdin })).toStrictEqual({
        ...empty,
        code: 0,
        fuel: 7,
        status: 'exited',
        stdout: new TextEncoder().encode(output),
      })
      expect(() => view.command.spawn({ name: other, stdin })).toThrow(new Os.HostError('denied'))

      const low = view.scope({ limits: { fuel: 1 } })
      expect(await low.command.exec({ name, stdin })).toStrictEqual({
        ...empty,
        fuel: 1,
        status: 'limited',
      })
    }
  })

  test('yields to the event loop during an all-utility pipeline', async () => {
    const copy = command({
      name: 'copy',
      run(ctx) {
        if (!ctx.initial) return { code: ctx.code, type: 'exit' }
        return { commands: [{ name: 'cat' }, { name: 'cat' }], type: 'pipeline' }
      },
    })
    await using os = await Lite.create({ limits: { pipeBytes: 1 }, programs: [copy, sh()] })
    const view = os.scope({ programs: ['cat', 'copy'] })
    expect(view.capabilities.commands).toStrictEqual(['copy', 'cat'])
    const job = view.command.spawn({ name: 'copy', stdin: new Uint8Array(4096) })
    const waiting = job.wait()
    await Timers.scheduler.yield()
    const result = await job.cancel()
    expect(await waiting).toBe(result)
    expect(result.status).toBe('cancelled')
    expect(result.fuel).toBeGreaterThan(0)
    expect(result.stdout.length).toBeLessThan(4096)
    expect(await view.scope({ programs: ['copy'] }).command.exec({ name: 'copy' })).toStrictEqual({
      ...empty,
      fuel: 1,
      status: 'failed',
    })
  })

  test('owns input and output across two jobs, cancellation and owner close', async () => {
    await using os = await Lite.create({ programs: [cat, pipe] })
    const stdin = Uint8Array.of(255, 0)
    const job = os.command.spawn({ name: 'pipe', stdin })
    stdin.fill(42)
    const pending = os.command.spawn({ name: 'cat' })
    const result = await job.wait()
    // Two parent polls plus six per stage: three reads, two writes and an exit.
    expect(result).toStrictEqual({
      ...empty,
      code: 7,
      fuel: 14,
      status: 'exited',
      stdout: Uint8Array.of(255, 0),
    })
    expect(await job.cancel()).toBe(result)
    await os.close()
    expect(await pending.wait()).toStrictEqual({ ...empty, fuel: 0, status: 'cancelled' })
    expect(await pending.cancel()).toBe(await pending.wait())
    expect(() => os.command.spawn({ name: 'cat' })).toThrow(new Os.HostError('closed'))
    expect(result.stdout).toStrictEqual(Uint8Array.of(255, 0))
  })

  test('narrows nested grants and fuel across descendants', async () => {
    await using os = await Lite.create({ programs: [cat, pipe] })
    const limits = { fuel: 3, memoryBytes: 16 << 20 }
    const view = os.scope({ limits })
    const programs = ['pipe']
    const restricted = view.scope({ programs })
    programs.push('cat')
    expect(restricted.capabilities.commands).toStrictEqual(['pipe'])
    expect(() => restricted.scope({ programs })).toThrow(new Os.HostError('denied'))
    expect(() => restricted.command.spawn({ name: 'cat' })).toThrow(new Os.HostError('denied'))
    expect(await restricted.command.exec({ name: 'pipe' })).toStrictEqual({
      ...empty,
      fuel: 1,
      status: 'failed',
    })
    for (const limits of [{ fuel: 4 }, { memoryBytes: (16 << 20) + 1 }])
      expect(() => view.scope({ limits })).toThrow(new Os.HostError('limit'))
    const tiny = view.scope({ limits: { memoryBytes: 1 } })
    expect(() => tiny.command.spawn({ name: 'cat' })).toThrow(new Os.HostError('limit'))
    expect(await view.command.exec({ name: 'pipe' })).toStrictEqual({
      ...empty,
      fuel: 3,
      status: 'limited',
    })
  })

  test('cancels before dispatch and rejects oversized admission', async () => {
    await using os = await Lite.create({ programs: [cat] })
    const job = os.command.spawn({ name: 'cat' })
    expect(await job.cancel()).toStrictEqual({ ...empty, fuel: 0, status: 'cancelled' })
    for (const length of [65537, 256 << 10])
      expect(() => os.command.spawn({ name: 'cat', stdin: new Uint8Array(length) })).toThrow(
        new Os.HostError('limit'),
      )
    expect(() => os.command.spawn({ args: ['\ud800'], name: 'cat' })).toThrow(
      new Os.HostError('invalid-text'),
    )
  })
})

describe('exec', () => {
  test('runs process utilities with bounded output, literal children and deadlines', async () => {
    await using os = await Lite.create({ permissions: { clock: true }, programs: [sh()] })
    const short = os.scope({ limits: { fuel: 3, outputBytes: 4 }, permissions: {} })
    const repeated = await short.command.exec({ args: ['A'], name: 'yes' })
    expect(repeated.status).toBe('limited')
    expect(repeated.stdout).toStrictEqual(Uint8Array.of(65, 10, 65, 10))

    const stdin = new TextEncoder().encode('a b\0c\0')
    const batch = { args: ['-0', '-n', '1', 'echo', 'item'], name: 'xargs', stdin }
    const result = await os.command.exec(batch)
    expect(result.status).toBe('exited')
    expect(new TextDecoder().decode(result.stdout)).toBe('item a b\nitem c\n')
    const restricted = os.scope({ programs: ['xargs', 'timeout'] })
    expect(() => restricted.command.spawn(batch)).toThrow(new Os.HostError('denied'))
    expect(() => restricted.command.spawn({ args: ['1', 'true'], name: 'timeout' })).toThrow(
      new Os.HostError('denied'),
    )

    for (const name of ['timeout', 'gtimeout']) {
      const capped = os.scope({ limits: { timerMs: 1 } })
      for (const args of [
        ['0', 'sleep', '.002'],
        ['.002', 'true'],
      ])
        expect(() => capped.command.spawn({ args, name })).toThrow(new Os.HostError('limit'))
      const expired = await os.command.exec({ args: ['0.001', 'sleep', '1'], name })
      expect(expired).toMatchObject({ code: 124, status: 'exited' })
      const early = await os.command.exec({ args: ['1', 'false'], name })
      expect(early).toMatchObject({ code: 1, status: 'exited' })
    }
    for (const input of [
      { args: ['-n', '0'], name: 'xargs' },
      { args: ['-1'], name: 'sleep' },
      { args: ['1', 'cat'], name: 'timeout' },
    ])
      expect(() => os.command.spawn(input)).toThrow(new Os.HostError('unsupported'))
  })

  test('reads the current workspace through direct utilities without an fs namespace', async () => {
    const path = '/work/data/list'
    await using os = await Lite.create({ files: { [path]: 'b\n' }, programs: [sh()] })
    expect('fs' in os).toBe(false)
    const reader = os.scope({ permissions: { read: [path] }, programs: ['cat'] })
    const pending = reader.command.spawn({ args: [path], name: 'cat' })
    const writer = os.scope({
      cwd: '/work/data',
      permissions: { write: ['/work/data'] },
      programs: ['tee'],
    })
    const stdin = Uint8Array.of(97, 10)
    const append = await writer.command.exec({ args: ['-a', 'list'], name: 'tee', stdin })
    // Tee reads twice, requests an append, emits and exits.
    const success = { ...empty, code: 0, status: 'exited' }
    expect(append).toStrictEqual({ ...success, fuel: 5, stdout: stdin })
    const result = await pending.wait()
    // Cat requests a file, charges one compute poll plus path and input bytes, then exits.
    expect(result).toStrictEqual({
      ...success,
      fuel: 3 + path.length + 4,
      stdout: Uint8Array.of(98, 10, 97, 10),
    })
    expect(await os.command.exec({ name: 'sort', stdin: result.stdout })).toStrictEqual({
      ...success,
      fuel: 8,
      stdout: Uint8Array.of(97, 10, 98, 10),
    })
  })

  test('lists, moves and removes private entries under narrowed grants', async () => {
    const cwd = '/work/data'
    const source = `${cwd}/z`
    const target = `${cwd}/a`
    await using os = await Lite.create({
      files: { [source]: 'Z', [target]: 'A', '/work/data/.hidden': '', '/work/data/sub/x': '' },
      programs: [fs(), sh()],
    })
    const list = { name: 'ls' }
    const move = { args: ['z', 'a'], name: 'mv' }
    const remove = { args: ['-f', 'a'], name: 'rm' }
    const reader = os.scope({ cwd, permissions: { read: [cwd] }, programs: ['ls', 'rm'] })
    const denied = { ...empty, fuel: 2, status: 'failed' }
    const success = { ...empty, code: 0, fuel: 2, status: 'exited' }

    expect(reader.capabilities.commands).toStrictEqual(['ls', 'rm'])
    expect(() => reader.command.spawn(move)).toThrow(new Os.HostError('denied'))
    expect(await reader.command.exec(remove)).toStrictEqual(denied)
    for (const permissions of [
      { read: [source], write: [source] },
      { read: [source], write: [target] },
      { write: [cwd] },
    ]) {
      const view = os.scope({ cwd, permissions, programs: ['ls', 'mv'] })
      expect(await view.command.exec(list)).toStrictEqual(denied)
      expect(await view.command.exec(move)).toStrictEqual(denied)
    }
    expect(await reader.command.exec(list)).toStrictEqual({
      ...success,
      fuel: 3 + 8,
      stdout: new TextEncoder().encode('a\nsub\nz\n'),
    })

    const writer = os.scope({
      cwd,
      permissions: { read: [source], write: [source, target] },
      programs: ['mv', 'rm'],
    })
    expect(await writer.command.exec(move)).toStrictEqual(success)
    expect(await os.fs.readFile({ path: target })).toStrictEqual(Uint8Array.of(90))
    expect(await writer.command.exec(remove)).toStrictEqual(success)
    expect(await writer.command.exec(remove)).toStrictEqual(success)
    expect(await reader.command.exec(list)).toStrictEqual({
      ...success,
      fuel: 3 + 4,
      stdout: new TextEncoder().encode('sub\n'),
    })
  })

  test('enforces path grants and transfer budgets before workspace writes', async () => {
    await using os = await Lite.create({
      files: { '/work/large': new Uint8Array(65537), '/work/x': 'AB' },
      programs: [fs(), sh()],
    })
    const read = { args: ['x'], name: 'cat' }
    const write = { args: ['x'], name: 'tee', stdin: Uint8Array.of(255) }
    const reader = os.scope({ permissions: { read: ['/work'] } })
    const denied = { ...empty, fuel: 2, status: 'failed' }
    for (const path of ['/tmp/item', '/etc/hosts', '/w/x', '../x'])
      expect(await reader.command.exec({ ...read, args: [path] })).toStrictEqual(denied)
    const tmp = os.scope({ permissions: { read: ['/tmp'] } })
    expect(await tmp.command.exec(read)).toStrictEqual(denied)
    expect(await reader.command.exec(write)).toStrictEqual({ ...denied, fuel: 4 })
    expect(await reader.command.exec({ ...read, args: ['absent'] })).toStrictEqual({
      ...empty,
      code: 1,
      fuel: 2,
      status: 'exited',
    })
    expect(await reader.command.exec({ ...read, args: ['large'] })).toStrictEqual({
      ...empty,
      fuel: 1,
      status: 'limited',
    })
    const limited = os.scope({ limits: { ioBytes: 1 } })
    expect(await limited.command.exec(read)).toStrictEqual({ ...empty, fuel: 1, status: 'limited' })
    expect(await limited.command.exec(write)).toStrictEqual({
      ...empty,
      fuel: 3,
      status: 'limited',
    })
    const small = os.scope({ limits: { fuel: 1 }, programs: ['tee'] })
    expect(await small.command.exec(write)).toStrictEqual({ ...empty, fuel: 1, status: 'limited' })
    const tiny = small.scope({ limits: { memoryBytes: 1 } })
    expect(() => tiny.command.spawn(write)).toThrow(new Os.HostError('limit'))
    expect(await os.command.spawn(write).cancel()).toStrictEqual({
      ...empty,
      fuel: 0,
      status: 'cancelled',
    })
    expect(await os.fs.readFile({ path: 'x' })).toStrictEqual(Uint8Array.of(65, 66))
    const clipped = os.scope({ limits: { outputBytes: 0 }, programs: ['tee'] })
    expect(await clipped.command.exec(write)).toStrictEqual({
      ...empty,
      code: 0,
      fuel: 5,
      status: 'exited',
      truncated: true,
    })
    expect(await os.fs.readFile({ path: 'x' })).toStrictEqual(write.stdin)
  })

  test('isolates scratch bytes across jobs and denies paths outside the scratch root', async () => {
    const scratch = command({
      name: 'scratch',
      run(ctx) {
        const path = ctx.args[0] ?? '/tmp/item'
        const id = (ctx.state[0] ?? 0) + 1
        ctx.state[0] = id
        if (ctx.reply?.type === 'denied') return { code: id, type: 'exit' }
        if (id === 1) return { id, kind: 'read', path, type: 'file' }
        if (id === 2 && ctx.reply?.type === 'missing')
          return { data: Uint8Array.of(255), id, kind: 'write', path, type: 'file' }
        if (id === 3 && ctx.reply?.type === 'ok')
          return { data: Uint8Array.of(0), id, kind: 'append', path, type: 'file' }
        if (id === 4 && ctx.reply?.type === 'ok') return { id, kind: 'read', path, type: 'file' }
        if (id === 5 && ctx.reply?.type === 'ok') return { bytes: ctx.reply.bytes, type: 'stdout' }
        if (id === 6) return { code: 0, type: 'exit' }
        return { type: 'fail' }
      },
    })
    await using os = await Os.create({ files: { '/work/x': 'private' }, programs: [scratch] })
    const input = { name: 'scratch' }
    const success = { ...empty, code: 0, fuel: 6, status: 'exited', stdout: Uint8Array.of(255, 0) }
    expect(await os.command.exec(input)).toStrictEqual(success)
    const tmp = os.scope({ permissions: { read: ['/tmp'], write: ['/tmp'] } })
    expect(await tmp.command.exec(input)).toStrictEqual(success)
    await expect(tmp.fs.readFile({ path: 'x' })).rejects.toThrow(new Os.HostError('denied'))
    const denied = { ...empty, code: 2, fuel: 2, status: 'exited' }
    for (const path of ['/tmp/../x', '/work/x', '/tmp/.'])
      expect(await os.command.exec({ ...input, args: [path] })).toStrictEqual(denied)
    await using mixed = await Lite.create({
      files: { '/work/x': 'private' },
      programs: [sh(), fs(), scratch],
    })
    expect(await mixed.command.exec({ ...input, args: ['/work/x'] })).toStrictEqual(denied)
    const read = tmp.scope({ permissions: { read: ['/tmp'] } })
    expect(await read.command.exec(input)).toStrictEqual({ ...denied, code: 3, fuel: 3 })
    const none = read.scope({ permissions: {} })
    expect(await none.scope({}).command.exec(input)).toStrictEqual(denied)
    expect(() => none.scope({ permissions: { read: ['/tmp'] } })).toThrow(
      new Os.HostError('denied'),
    )
    await using bare = await Lite.create({ permissions: {}, programs: [scratch] })
    expect(await bare.command.exec(input)).toStrictEqual(denied)
  })

  test('bounds pipe writes, output retention and transfers independently', async () => {
    const write = command({
      name: 'write',
      run(ctx) {
        if (ctx.initial) return { bytes: Uint8Array.of(1, 2), type: 'stdout' }
        return { code: ctx.count, type: 'exit' }
      },
    })
    const pipeline = command({
      name: 'pipeline',
      run(ctx) {
        if (!ctx.initial) return { code: ctx.code, type: 'exit' }
        return { commands: [{ name: 'write' }, { name: 'cat' }], type: 'pipeline' }
      },
    })
    await using os = await Lite.create({ programs: [cat, pipeline, write] })
    const view = os.scope({ limits: { ioBytes: 3, outputBytes: 1, pipeBytes: 1 } })
    expect(await view.command.exec({ name: 'pipeline' })).toStrictEqual({
      ...empty,
      code: 0,
      fuel: 8,
      status: 'exited',
      stdout: Uint8Array.of(1),
    })
    expect(await view.command.exec({ name: 'write' })).toStrictEqual({
      code: 2,
      fuel: 2,
      status: 'exited',
      stderr: new Uint8Array(),
      stdout: Uint8Array.of(1),
      truncated: true,
    })
    const limited = view.scope({ limits: { ioBytes: 1 } })
    expect(await limited.command.exec({ name: 'write' })).toStrictEqual({
      ...empty,
      fuel: 1,
      status: 'limited',
    })
    for (const limits of [{ ioBytes: 4 }, { outputBytes: 2 }, { pipeBytes: 2 }, { pipeBytes: 0 }])
      expect(() => view.scope({ limits })).toThrow(new Os.HostError('limit'))
  })

  test('preserves literal arguments, byte streams, acknowledgements and nonzero exit', async () => {
    const report = command({
      name: 'report',
      run(ctx) {
        if (ctx.name !== 'report' || ctx.args[0] !== 'a | β' || ctx.broken) return { type: 'fail' }
        if (ctx.initial) return { bytes: Uint8Array.of(255, 0, 65), type: 'stdout' }
        if (ctx.count === 3) return { bytes: new TextEncoder().encode('note'), type: 'stderr' }
        return { code: 7, type: 'exit' }
      },
    })
    await using os = await Lite.create({ limits: { fuel: 3 }, programs: [report] })
    const args = ['a | β']
    const job = os.command.spawn({ args, name: 'report' })
    args[0] = 'changed'
    expect(await job.wait()).toStrictEqual({
      code: 7,
      fuel: 3,
      status: 'exited',
      stderr: new TextEncoder().encode('note'),
      stdout: Uint8Array.of(255, 0, 65),
      truncated: false,
    })
  })

  test('distinguishes failed handlers, truncation and fuel exhaustion', async () => {
    const run = command({
      name: 'run',
      run(ctx) {
        if (ctx.args[0] === 'throw') throw new Error('private')
        if (ctx.args[0] === 'bad') return { size: -1, type: 'read' }
        if (ctx.args[0] === 'fail') return { type: 'fail' }
        if (ctx.initial) return { bytes: new Uint8Array(65536), type: 'stdout' }
        if (ctx.count === 65536) return { bytes: Uint8Array.of(1), type: 'stdout' }
        return { type: 'yield' }
      },
    })
    await using os = await Lite.create({ limits: { fuel: 3 }, programs: [run] })
    for (const arg of ['throw', 'bad', 'fail'])
      expect(await os.command.exec({ args: [arg], name: 'run' })).toStrictEqual({
        ...empty,
        fuel: 1,
        status: 'failed',
      })
    expect(await os.command.exec({ name: 'run' })).toStrictEqual({
      ...empty,
      fuel: 3,
      status: 'limited',
      stdout: new Uint8Array(65536),
      truncated: true,
    })
  })
})
