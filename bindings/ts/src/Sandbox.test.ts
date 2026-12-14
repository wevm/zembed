/** Drive the installed JavaScript interpreter through its owner and narrower views. @module */
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, program } from 'zembed/programs'
import { memory } from 'zembed/stores'

const limits = { fuel: 10_000_000_000, memoryBytes: 64 << 20 }
const defaultFiles = { cwd: '/work', permissions: { read: ['/work'], write: ['/work'] }, limits }

describe('create', () => {
  test('fills missing programs without granting guest tools or widening views', async () => {
    await using full = await Sandbox.create()
    await using defaults = await Sandbox.create({ programs: [] })
    await using disk = await Sandbox.create({ programs: [fs()] })
    for (const sandbox of [full, defaults, disk]) {
      expect(sandbox.capabilities).toStrictEqual({
        ...defaultFiles,
        programs: [],
        languages: ['js'],
      })
      await sandbox.fs.writeText({ path: 'x', text: 'private' })
      expect((await sandbox.fs.readText({ path: 'x' })).text).toBe('private')
      expect(await sandbox.js.exec({ source: 'text(typeof globalThis.fs)' })).toStrictEqual({
        code: 0,
        output: [{ text: 'undefined', type: 'text' }],
        status: 'exited',
      })
      const disabled = sandbox.scope({ programs: [] })
      await expect(disabled.fs.readFile({ path: 'x' })).rejects.toThrow(
        new Sandbox.HostError('denied'),
      )
      expect(() => disabled.scope({ programs: ['fs'] })).toThrow(new Sandbox.HostError('denied'))
    }
    await using empty = await Lite.create()
    expect('fs' in empty).toBe(false)
    expect('js' in empty).toBe(false)
    expect(() => empty.scope({ programs: ['js'] })).toThrow(new Sandbox.HostError('denied'))
    await using js = await Lite.create({ programs: [javascript()] })
    expect('fs' in js).toBe(false)
    expect((await js.js.exec({ source: 'text(42)' })).status).toBe('exited')
  })

  test('runs typed source against private files unless JavaScript opts out', async () => {
    const source = `const n: number = 21
      await sandbox.fs.writeText({ path: 'n', text: String(n * 2) })
      text((await sandbox.fs.readText({ path: 'n' })).text)`
    await using owner = await Sandbox.create()
    await using plain = await Sandbox.create({ programs: [javascript({ typescript: false })] })
    expect(await owner.js.exec({ source })).toStrictEqual({
      code: 0,
      output: [{ type: 'text', text: '42' }],
      status: 'exited',
    })
    expect((await owner.fs.readText({ path: 'n' })).text).toBe('42')
    expect((await plain.js.exec({ source })).status).toBe('failed')
    expect((await plain.js.exec({ source: 'text(42)' })).status).toBe('exited')
  })

  test('registration grants the named program and nothing else', async () => {
    const sandbox = await Sandbox.create({
      programs: [program({ name: 'market', actions: { price: () => 21 } })],
    })
    try {
      await sandbox.fs.writeText({ path: 'price', text: '21' })
      expect(sandbox.capabilities).toStrictEqual({
        ...defaultFiles,
        programs: ['market'],
        languages: ['js'],
      })
      expect(await sandbox.js.exec({ source: 'text(await sandbox.market.price())' })).toStrictEqual(
        {
          code: 0,
          output: [{ text: '21', type: 'text' }],
          status: 'exited',
        },
      )
      expect(await sandbox.js.exec({ source: 'await tools.other()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(() => sandbox.scope({ programs: ['other'] })).toThrow(new Sandbox.HostError('denied'))
    } finally {
      await sandbox.close()
    }
  })

  test('rejects duplicate programs and unsupported options', async () => {
    // @ts-expect-error Untyped callers can request duplicate interpreters.
    await expect(Sandbox.create({ programs: [javascript(), javascript()] })).rejects.toThrow(
      new Sandbox.HostError('unsupported'),
    )
    // @ts-expect-error The host cannot add a filesystem to a fresh run.
    await expect(Sandbox.create({ mounts: {}, programs: [javascript()] })).rejects.toThrow(
      new Sandbox.HostError('unsupported'),
    )
    // @ts-expect-error The program cannot grant itself host files.
    expect(() => javascript({ mounts: {} })).toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      // @ts-expect-error Private roots require the filesystem in lite.
      Lite.create({ permissions: { read: [] }, programs: [javascript()] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      Sandbox.create({ programs: [program({ name: 'market', actions: { '': () => 1 } })] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      Sandbox.create({ programs: [program({ name: 'invoke', actions: { price: () => 1 } })] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
  })
})

describe('scope', () => {
  test('revokes descendants during a wait without affecting a sibling', async () => {
    const entered = Promise.withResolvers<AbortSignal>()
    const release = Promise.withResolvers<void>()
    const settled = Promise.withResolvers<string>()
    const job = program({
      name: 'job',
      actions: {
        async save(_, context) {
          entered.resolve(context.signal)
          await release.promise
          const write = context.sandbox.fs.writeText({ path: 'n', text: 'stale' })
          settled.resolve(
            write.then(
              (result) => result.status,
              (error) => error.code,
            ),
          )
          return null
        },
      },
    })
    await using owner = await Sandbox.create({ programs: [job] })
    const parent = owner.scope({})
    const child = parent.scope({})
    const sibling = owner.scope({})
    const run = child.js.exec({ source: 'await sandbox.job.save()' })
    const signal = await entered.promise
    parent.revoke()
    parent.revoke()
    release.resolve()
    expect(signal.aborted).toBe(true)
    expect(await run).toStrictEqual({ status: 'cancelled', output: [] })
    expect(await settled.promise).toBe('closed')
    expect(() => child.scope({})).toThrow(new Sandbox.HostError('closed'))
    await expect(child.js.exec({ source: 'text(0)' })).rejects.toMatchObject({ code: 'closed' })
    await sibling.fs.writeText({ path: 'n', text: 'fresh' })
    expect((await owner.fs.readText({ path: 'n' })).text).toBe('fresh')
  })

  test('rechecks a queued private write before changing the stored volume', async () => {
    await using owner = await Sandbox.create({ store: memory(), files: { '/work/n': 'A' } })
    const branch = owner.scope({})
    const pending = branch.scope({}).fs.appendFile({ path: 'n', data: 'B' })
    branch.revoke()
    await expect(pending).rejects.toMatchObject({ code: 'closed' })
    expect((await owner.fs.readText({ path: 'n' })).text).toBe('A')
  })

  test('holds revoked action slots until each callback settles', async () => {
    const release = Promise.withResolvers<number>()
    await using owner = await Lite.create({
      programs: [
        program({
          name: 'jobs',
          actions: { wait: () => release.promise, ping: () => 42 },
        }),
      ],
    })
    const group = owner.scope({})
    const pending = Array.from({ length: 256 }, () => group.jobs.wait())
    group.revoke()
    await expect(owner.jobs.ping()).rejects.toMatchObject({ code: 'limit' })
    release.resolve(1)
    for (const job of pending) await expect(job).rejects.toMatchObject({ code: 'closed' })
    expect(await owner.jobs.ping()).toBe(42)
  })

  test('expires a context even when the first access follows settlement', async () => {
    const saved = Promise.withResolvers<() => AbortSignal>()
    const job = program({
      name: 'job',
      actions: {
        save(_, context) {
          saved.resolve(() => context.signal)
          return null
        },
      },
    })
    await using owner = await Lite.create({ programs: [job] })
    await owner.job.save(null)
    const signal = await saved.promise
    expect(signal().aborted).toBe(true)
    expect(signal()).toBe(signal())
  })

  test('passes the caller’s file grants only for the lifetime of the invocation', async () => {
    const saved = Promise.withResolvers<() => Promise<unknown>>()
    const report = program({
      name: 'report',
      actions: {
        async load(_, context) {
          const read = () => context.sandbox.fs.readText({ path: 'data' })
          saved.resolve(read)
          return (await read()).text
        },
      },
    })
    await using owner = await Sandbox.create({ files: { '/work/data': '21' }, programs: [report] })
    expect(await owner.report.load(null)).toBe('21')
    const retained = await saved.promise
    await expect(retained()).rejects.toThrow()
    const source = `text(await sandbox.report.load().catch(() => 'denied'))`
    for (const view of [
      owner.scope({ permissions: {} }),
      owner.scope({ programs: ['js', 'report'] }),
    ]) {
      expect((await view.js.exec({ source })).output).toStrictEqual([
        { type: 'text', text: 'denied' },
      ])
    }
    expect((await owner.js.exec({ source })).output).toStrictEqual([{ type: 'text', text: '21' }])
  })

  test('charges siblings and descendants against one call budget', async () => {
    let calls = 0
    const leaf = program({ name: 'leaf', actions: { tick: () => ++calls } })
    const batch = program({
      name: 'batch',
      actions: {
        async run(count: number, context) {
          for (let i = 0; i < count; i++) await context.sandbox.leaf!.tick!()
          return calls
        },
      },
    })
    await using owner = await Sandbox.create({ programs: [batch, leaf] })
    await expect(owner.batch.run(256)).rejects.toThrow(new Sandbox.HostError('limit'))
    expect(calls).toBe(255)
    expect(await owner.batch.run(1)).toBe(256)
  })

  test('captures registration and checks a whole batch before dispatch', async () => {
    const grants = ['market', 'js']
    const calls: number[] = []
    const tools = {
      price: () => {
        calls.push(21)
        return 21
      },
    }
    const owner = Sandbox.create({ programs: [program({ name: 'market', actions: tools })] })
    tools.price = () => 99
    const sandbox = await owner
    try {
      const view = sandbox.scope({ programs: grants })
      grants.length = 0
      expect('close' in view).toBe(false)
      expect(view.capabilities).toStrictEqual({ limits, programs: ['market'], languages: ['js'] })
      expect(
        await view.js.exec({ source: 'text(2 * await sandbox.market.price())' }),
      ).toStrictEqual({
        code: 0,
        output: [{ text: '42', type: 'text' }],
        status: 'exited',
      })
      const bare = view.scope({ programs: ['js'] })
      expect(bare.capabilities).toStrictEqual({ limits, programs: [], languages: ['js'] })
      expect(await bare.js.exec({ source: 'await sandbox.market.price()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(
        await view.js.exec({
          source: 'await Promise.all([sandbox.market.price(),sandbox.market.hidden()])',
        }),
      ).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const source = 'await sandbox.market.price()'
      await expect(bare.js.exec({ source, programs: ['js', 'market'] })).rejects.toThrow(
        new Sandbox.HostError('denied'),
      )
      expect(await view.js.exec({ source, programs: ['js'] })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const disabled = view.scope({ programs: [] })
      expect(disabled.capabilities).toStrictEqual({ limits, programs: [], languages: [] })
      expect(() => disabled.scope({ programs: ['js'] })).toThrow(new Sandbox.HostError('denied'))
      expect(() => view.scope({ programs: ['js', 'js'] })).toThrow(
        new Sandbox.HostError('unsupported'),
      )
      await expect(view.js.exec({ programs: [], source })).rejects.toThrow(
        new Sandbox.HostError('denied'),
      )
      await expect(disabled.js.exec({ source })).rejects.toThrow(new Sandbox.HostError('denied'))
      await expect(
        // @ts-expect-error Reject unserved options before dispatch.
        view.js.exec({ command: 'js', source: 'await sandbox.market.price()' }),
      ).rejects.toThrow(new Sandbox.HostError('unsupported'))
      expect(calls).toStrictEqual([21])
    } finally {
      await sandbox.close()
    }
  })
})

describe('exec', () => {
  test('stops at the cumulative action limit before dispatching a partial batch', async () => {
    let count = 0
    await using sandbox = await Sandbox.create({
      programs: [program({ name: 'counter', actions: { next: () => ++count } })],
    })
    for (const n of [256, 255]) {
      count = 0
      const result = await sandbox.js.exec({
        source: `
          for (let i = 0; i < ${n}; i++) await sandbox.counter.next()
          text('before')
          try {
            await Promise.all(Array.from({ length: ${257 - n} }, () => sandbox.counter.next()))
          } catch {}
          text('after')
        `,
      })
      expect(result).toStrictEqual({
        limit: 'operations',
        output: [{ text: 'before', type: 'text' }],
        status: 'limited',
      })
      expect(count).toBe(n)
    }
  })

  test('checks pending calls before dispatch and keeps prior output', async () => {
    let count = 0
    const sandbox = await Sandbox.create({
      programs: [program({ name: 'counter', actions: { next: () => ++count } })],
    })
    try {
      expect(
        await sandbox.js.exec({
          source: `text(1);await Promise.all(Array.from({length:257},()=>sandbox.counter.next()))`,
        }),
      ).toStrictEqual({
        limit: 'operations',
        output: [{ text: '1', type: 'text' }],
        status: 'limited',
      })
      expect(
        await sandbox.js.exec({
          source: `text(Math.max(...await Promise.all(Array.from({length:256},()=>sandbox.counter.next()))))`,
        }),
      ).toStrictEqual({ code: 0, output: [{ text: '256', type: 'text' }], status: 'exited' })
    } finally {
      await sandbox.close()
    }
  })

  test('each run starts with fresh globals, zero clocks and the same seed', async () => {
    const sandbox = await Sandbox.create({ programs: [javascript()] })
    try {
      const source =
        'text([typeof x,Date.now(),performance.now(),performance.timeOrigin]);text(Math.random());globalThis.x=1'
      const first = await sandbox.js.exec({ source })
      expect(first.output[0]).toStrictEqual({ text: '["undefined",0,0,0]', type: 'text' })
      expect(await sandbox.js.exec({ source })).toStrictEqual(first)
      expect(
        await sandbox.js.exec({ source: 'await new Promise(r=>setTimeout(r,1))' }),
      ).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
    } finally {
      await sandbox.close()
    }
  })

  test('only sessions and manual cells inherit the registered clock', async () => {
    await using sandbox = await Sandbox.create({
      programs: [
        javascript({
          lib: ['node'],
          sandbox: { clock: { monotonic: () => 22, wall: () => 111 } },
        }),
      ],
    })
    const source = 'text([Date.now(),performance.now()])'
    expect(await sandbox.js.exec({ source })).toStrictEqual({
      code: 0,
      output: [{ text: '[0,0]', type: 'text' }],
      status: 'exited',
    })
    const session = sandbox.js.session.create()
    const cell = sandbox.js.spawn({ source })
    const output = [{ text: '[111,22]', type: 'text' }]
    expect(cell.state.events).toStrictEqual(output)
    expect(await session.exec({ source })).toStrictEqual({ output, status: 'done', stored: {} })
  })

  test('never rounds a cell budget up or down to unlimited', async () => {
    await using small = await Sandbox.create({ limits: { fuel: 19_999 }, programs: [javascript()] })
    const source = 'text(42)'
    expect((await small.js.exec({ source })).status).toBe('exited')
    expect(() => small.js.spawn({ source })).toThrow(new Sandbox.HostError('limit'))
    expect(() => small.js.session.create()).toThrow(new Sandbox.HostError('limit'))

    await using sandbox = await Sandbox.create({
      limits: { fuel: 20_000 },
      programs: [javascript()],
    })
    expect(sandbox.js.spawn({ source }).state.status).toBe('done')
    expect(() => sandbox.js.session.create({ limits: { maxChecks: 2 } })).toThrow('policy')
  })

  test('distinguishes guest exceptions from real fuel and heap limits', async () => {
    const sandbox = await Sandbox.create({ limits: { fuel: 100_000 }, programs: [javascript()] })
    try {
      const view = sandbox.scope({ limits: { memoryBytes: 2 << 20 } })
      for (const limits of [
        { fuel: 0 },
        { fuel: 100_001 },
        { memoryBytes: (2 << 20) - 1 },
        { memoryBytes: (2 << 20) + 1 },
      ])
        await expect(view.js.exec({ limits, source: 'text(1)' })).rejects.toThrow(
          new Sandbox.HostError('limit'),
        )
      for (const source of [
        "throw 'the cell ran past its step budget'",
        "throw new InternalError('out of memory')",
      ])
        expect(await view.js.exec({ source })).toStrictEqual({
          output: [],
          reason: 'guest',
          status: 'failed',
        })
      for (const fuel of [1, 21_000])
        expect(await view.js.exec({ limits: { fuel }, source: 'for(;;){}' })).toStrictEqual({
          limit: 'fuel',
          output: [],
          status: 'limited',
        })
      expect(
        await view.js.exec({ source: 'let a=[];for(;;)a.push(new Array(1000).fill(100))' }),
      ).toStrictEqual({ limit: 'memoryBytes', output: [], status: 'limited' })
    } finally {
      await sandbox.close()
    }
  })
})

describe('close', () => {
  test('owner disposal invalidates sessions and suspended cells, even through saved methods', async () => {
    const sandbox = await Sandbox.create({ programs: [javascript()] })
    const { spawn, session } = sandbox.js
    const cell = spawn({ source: 'await tools.wait()' })
    const realm = session.create()
    const turn = realm.spawn({ source: 'await tools.wait()' })
    expect(cell.state.status).toBe('waiting')
    expect(turn.state.status).toBe('waiting')
    expect('session' in sandbox.scope({}).js).toBe(false)
    await sandbox.close()
    expect(() => spawn({ source: '' })).toThrow('closed')
    expect(() => session.create()).toThrow('closed')
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => turn.resolve({ id: 1, value: 42 })).toThrow('closed')
    expect(() => realm.spawn({ source: '' })).toThrow('closed')
  })

  test('await using revokes a view when its owner leaves scope', async () => {
    async function openView() {
      await using sandbox = await Sandbox.create({ programs: [javascript()] })
      return sandbox.scope({})
    }

    const view = await openView()
    expect(Symbol.asyncDispose in view).toBe(false)
    await expect(view.js.exec({ source: 'text(1)' })).rejects.toThrow(
      new Sandbox.HostError('closed'),
    )
  })

  test('cancel interrupts one wait, close interrupts the other and revokes all views', async () => {
    const started = Promise.withResolvers<void>()
    const signals: AbortSignal[] = []
    const sandbox = await Sandbox.create({
      programs: [
        program({
          name: 'gate',
          actions: {
            hold: (_, options) => {
              signals.push(options.signal)
              if (signals.length === 2) started.resolve()
              return new Promise<null>((resolve) =>
                options.signal.addEventListener('abort', () => resolve(null)),
              )
            },
          },
        }),
      ],
    })
    const view = sandbox.scope({})
    const controller = new AbortController()
    try {
      const one = view.js.exec({ signal: controller.signal, source: 'await sandbox.gate.hold()' })
      const two = sandbox.js.exec({ source: 'await sandbox.gate.hold()' })
      await started.promise
      controller.abort()
      expect(await one).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, false])
      await sandbox.close()
      expect(await two).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, true])
      await expect(view.js.exec({ source: '' })).rejects.toThrow(new Sandbox.HostError('closed'))
      expect(() => view.scope({})).toThrow(new Sandbox.HostError('closed'))
    } finally {
      await sandbox.close()
    }
  })
})
