/** Drive the installed JavaScript interpreter through its owner and narrower views. @module */
import { type CellEvent, Errors, type Json, Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, search, tool } from 'zembed/tools'
import { z } from 'zod'
import { memory } from 'zembed/stores'
import * as child from 'node:child_process'
import * as nodeFs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'

const limits = { fuel: 100_000_000, memoryBytes: 64 << 20 }
const defaultFiles = {
  cwd: '/work',
  env: [],
  net: [],
  permissions: { read: ['/work'], write: ['/work'] },
  limits,
}

describe('create', () => {
  test('keeps tools under sandbox so no tool name clashes with a global', async () => {
    await using box = await Sandbox.create({
      tools: [javascript({ lib: ['web'] }), tool({ name: 'fetch', actions: { get: () => 21 } })],
    })
    const run = await box.js.exec(
      'text([typeof fetch, typeof globalThis.fs, await tools.fetch.get()])',
    )
    expect(run.output).toStrictEqual([{ text: '["function","undefined",21]', type: 'text' }])
    const session = box.js.session.create()
    try {
      await session.exec('var fetch = 1; var fs = 2')
      const next = await session.exec('text([fetch, fs, await tools.fetch.get()])')
      expect(next.output).toStrictEqual([{ text: '[1,2,21]', type: 'text' }])
    } finally {
      session.close()
    }
  })

  test('shares default tools with guests without widening views', async () => {
    await using full = await Sandbox.create()
    await using defaults = await Sandbox.create({ tools: [] })
    await using disk = await Sandbox.create({ tools: [fs()] })
    for (const sandbox of [full, defaults, disk]) {
      expect(sandbox.capabilities).toStrictEqual({
        ...defaultFiles,
        tools: [],
        languages: ['js'],
      })
      await sandbox.fs.writeText('x', 'private')
      expect((await sandbox.fs.readText('x')).text).toBe('private')
      expect(await sandbox.js.exec(`text(await tools.fs.readFile('x', 'utf8'))`)).toStrictEqual({
        logs: [],
        output: [{ text: 'private', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      const disabled = sandbox.scope({ tools: [] })
      await expect(disabled.fs.readFile('x')).rejects.toThrow(new Sandbox.HostError('denied'))
      expect(() => disabled.scope({ tools: ['fs', 'js'] })).toThrow(new Sandbox.HostError('denied'))
    }
    await using empty = await Lite.create()
    expect('fs' in empty).toBe(false)
    expect('js' in empty).toBe(false)
    expect(() => empty.scope({ tools: ['js'] })).toThrow(new Sandbox.HostError('denied'))
    await using js = await Lite.create({ tools: [javascript()] })
    expect('fs' in js).toBe(false)
    expect((await js.js.exec('text(42)')).status).toBe('ok')
  })

  test('runs typed source against private files unless JavaScript opts out', async () => {
    const source = `const n: number = 21
      await tools.fs.writeText({ path: 'n', text: String(n * 2) })
      text((await tools.fs.readText({ path: 'n' })).text)`
    await using owner = await Sandbox.create()
    await using plain = await Sandbox.create({ tools: [javascript({ typescript: false })] })
    expect(await owner.js.exec(source)).toStrictEqual({
      logs: [],
      output: [{ type: 'text', text: '42' }],
      status: 'ok',
      stored: {},
    })
    expect((await owner.fs.readText('n')).text).toBe('42')
    expect((await plain.js.exec(source)).status).toBe('failed')
    expect((await plain.js.exec('text(42)')).status).toBe('ok')
  })

  test('registration grants the named tool and nothing else', async () => {
    const sandbox = await Sandbox.create({
      tools: [tool({ name: 'market', actions: { price: () => 21 } })],
    })
    try {
      await sandbox.fs.writeText('price', '21')
      expect(sandbox.capabilities).toStrictEqual({
        ...defaultFiles,
        tools: ['market'],
        languages: ['js'],
      })
      expect(await sandbox.js.exec('text(await tools.market.price())')).toStrictEqual({
        logs: [],
        output: [{ text: '21', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      expect(await sandbox.js.exec('await tools.other()')).toStrictEqual({
        logs: [],
        output: [],
        status: 'denied',
        stored: {},
        tool: 'other',
      })
      expect(() => sandbox.scope({ tools: ['other'] })).toThrow(new Sandbox.HostError('denied'))
    } finally {
      await sandbox.close()
    }
  })

  test('rejects duplicate tools and unsupported options', async () => {
    // @ts-expect-error Untyped callers can request duplicate interpreters.
    await expect(Sandbox.create({ tools: [javascript(), javascript()] })).rejects.toThrow(
      new Sandbox.HostError('unsupported'),
    )
    // @ts-expect-error The host cannot add a filesystem to a fresh run.
    await expect(Sandbox.create({ mounts: {}, tools: [javascript()] })).rejects.toThrow(
      new Sandbox.HostError('unsupported'),
    )
    // @ts-expect-error The tool cannot grant itself host files.
    expect(() => javascript({ mounts: {} })).toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      // @ts-expect-error Private roots require the filesystem in lite.
      Lite.create({ permissions: { read: [] }, tools: [javascript()] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      Sandbox.create({ tools: [tool({ name: 'market', actions: { '': () => 1 } })] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
    await expect(
      Sandbox.create({ tools: [tool({ name: 'invoke', actions: { price: () => 1 } })] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
  })

  test('rejects malformed tools, sources, grants and ceilings before creation', async () => {
    const unsupported = new Sandbox.HostError('unsupported')
    const invalid = [
      { tools: 'js' },
      { tools: [null] },
      { tools: [{ name: 'market' }] },
      { tools: [{ actions: [], name: 'market' }] },
      { tools: [{ actions: { price: 21 }, name: 'market' }] },
      { tools: [{ actions: { price: { description: 'Quotes.' } }, name: 'market' }] },
      { tools: [{ actions: { price: { description: 1, run: () => 21 } }, name: 'market' }] },
      { tools: [{ actions: { price: { input: {}, run: () => 21 } }, name: 'market' }] },
      { tools: [{ actions: { toString: () => 1 }, name: 'market' }] },
      { env: [] },
      { env: { A: 1 } },
      { env: { 'A=B': 'x' } },
      { env: { A: 'x\0' } },
      { permissions: { net: 'example.org' } },
      { clock: null },
      { clock: { wall: () => 1 } },
      { random: null },
      { random: { number: () => 0 } },
      { limits: { cpu: 1 } },
      { limits: [] },
      { store: undefined },
    ]
    for (const options of invalid)
      await expect(Sandbox.create(options as Sandbox.create.Options)).rejects.toThrow(unsupported)
    for (const limits of [
      { fuel: 0 },
      { fuel: 1.5 },
      { fuel: 10_000_000_001 },
      { memoryBytes: (2 << 20) - 1 },
      { memoryBytes: (64 << 20) + 1 },
    ])
      await expect(Sandbox.create({ limits })).rejects.toThrow(new Sandbox.HostError('limit'))
    // The default grants 100 million units, and a host may grant up to 10 billion.
    await using busy = await Sandbox.create({ limits: { fuel: 10_000_000_000 } })
    expect(busy.capabilities.limits.fuel).toBe(10_000_000_000)
    await expect(
      // @ts-expect-error Restore never seeds files.
      Sandbox.restore({ files: { '/work/a': 'A' }, store: memory() }),
    ).rejects.toThrow(unsupported)
    // @ts-expect-error Restore requires a store.
    await expect(Sandbox.restore({})).rejects.toThrow(unsupported)
    for (const options of [null, [], { image: 1, mode: 'x' }])
      // @ts-expect-error Untyped callers can pass any registration options.
      expect(() => fs(options)).toThrow(unsupported)
    // @ts-expect-error The syntax switch takes a boolean.
    expect(() => javascript({ typescript: 'yes' })).toThrow(unsupported)
  })
  test('prefetches the module its tools select, which later sandboxes reuse', async () => {
    const tools = [javascript({ lib: ['web'] })] as const
    expect(await Sandbox.prefetch({ tools })).toBeUndefined()
    await using sandbox = await Sandbox.create({ tools })
    const run = await sandbox.js.exec('text(new URL("/docs", "https://zembed.sh").href)')
    expect(run.output).toStrictEqual([{ type: 'text', text: 'https://zembed.sh/docs' }])
    // @ts-expect-error Untyped callers can pass a tool that is not a list.
    await expect(Sandbox.prefetch({ tools: tools[0] })).rejects.toThrow(
      new Sandbox.HostError('unsupported'),
    )
  })
})

describe('scope', () => {
  test('validates each grant and narrows environment names', async () => {
    await using box = await Sandbox.create({
      env: { A: '1', B: '2' },
      tools: [javascript({ lib: ['node'] })],
    })
    const unsupported = new Sandbox.HostError('unsupported')
    for (const options of [
      { permissions: { net: 'example.org' } },
      { permissions: { env: ['A', 'A'] } },
      { permissions: { env: [''] } },
      { limits: { cpu: 1 } },
      { tools: 'js' },
      { mounts: {} },
    ])
      expect(() => box.scope(options as Sandbox.Scope)).toThrow(unsupported)
    expect(() => box.scope({ permissions: { env: ['HOME'] } })).toThrow(
      new Sandbox.HostError('denied'),
    )
    for (const fuel of [100_000_001, 10_000_000_001])
      expect(() => box.scope({ limits: { fuel } })).toThrow(new Sandbox.HostError('limit'))
    const view = box.scope({ permissions: { env: ['B'] } })
    expect(view.capabilities.env).toStrictEqual(['B'])
    expect(await view.js.exec('text(process.env.A + process.env.B)')).toStrictEqual({
      logs: [],
      output: [{ text: 'undefined2', type: 'text' }],
      status: 'ok',
      stored: {},
    })
    await using lite = await Lite.create({ tools: [javascript()] })
    // A sandbox without files has no directory.
    expect(() => lite.scope({ cwd: '/work' })).toThrow(unsupported)
    expect(() => lite.scope({ permissions: { read: [] } })).toThrow(unsupported)
  })

  test('revokes descendants during a wait without affecting a sibling', async () => {
    const entered = Promise.withResolvers<AbortSignal>()
    const release = Promise.withResolvers<void>()
    const settled = Promise.withResolvers<string>()
    const job = tool({
      name: 'job',
      actions: {
        async save(_, context) {
          entered.resolve(context.signal)
          await release.promise
          const write = context.sandbox.fs.writeText('n', 'stale')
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
    await using owner = await Sandbox.create({ tools: [job] })
    const parent = owner.scope({})
    const child = parent.scope({})
    const sibling = owner.scope({})
    const run = child.js.exec('await tools.job.save()')
    const signal = await entered.promise
    parent.revoke()
    parent.revoke()
    release.resolve()
    expect(signal.aborted).toBe(true)
    expect(await run).toStrictEqual({ logs: [], output: [], status: 'cancelled', stored: {} })
    expect(await settled.promise).toBe('closed')
    expect(() => child.scope({})).toThrow(new Sandbox.HostError('closed'))
    await expect(child.js.exec('text(0)')).rejects.toMatchObject({ code: 'closed' })
    await sibling.fs.writeText('n', 'fresh')
    expect((await owner.fs.readText('n')).text).toBe('fresh')
  })

  test('rechecks a queued private write before changing the stored volume', async () => {
    await using owner = await Sandbox.create({ store: memory(), files: { '/work/n': 'A' } })
    const branch = owner.scope({})
    const pending = branch.scope({}).fs.appendFile('n', 'B')
    branch.revoke()
    await expect(pending).rejects.toMatchObject({ code: 'closed' })
    expect((await owner.fs.readText('n')).text).toBe('A')
  })

  test('holds revoked action slots until each callback settles', async () => {
    const release = Promise.withResolvers<number>()
    await using owner = await Lite.create({
      tools: [
        tool({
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
    const job = tool({
      name: 'job',
      actions: {
        save(_, context) {
          saved.resolve(() => context.signal)
          return null
        },
      },
    })
    await using owner = await Lite.create({ tools: [job] })
    await owner.job.save(null)
    const signal = await saved.promise
    expect(signal().aborted).toBe(true)
    expect(signal()).toBe(signal())
  })

  test('passes the caller’s file grants only for the lifetime of the invocation', async () => {
    const saved = Promise.withResolvers<() => Promise<unknown>>()
    const report = tool({
      name: 'report',
      actions: {
        async load(_, context) {
          const read = () => context.sandbox.fs.readText('data')
          saved.resolve(read)
          return (await read()).text
        },
      },
    })
    await using owner = await Sandbox.create({ files: { '/work/data': '21' }, tools: [report] })
    expect(await owner.report.load(null)).toBe('21')
    const retained = await saved.promise
    await expect(retained()).rejects.toThrow()
    const source = `text(await tools.report.load().catch(() => 'denied'))`
    for (const view of [
      owner.scope({ permissions: { read: [], write: [] } }),
      owner.scope({ tools: ['js', 'report'] }),
    ]) {
      expect((await view.js.exec(source)).output).toStrictEqual([{ type: 'text', text: 'denied' }])
    }
    expect((await owner.js.exec(source)).output).toStrictEqual([{ type: 'text', text: '21' }])
  })

  test('charges siblings and descendants against one call budget', async () => {
    let calls = 0
    const leaf = tool({ name: 'leaf', actions: { tick: () => ++calls } })
    const batch = tool({
      name: 'batch',
      actions: {
        async run(count: number, context) {
          for (let i = 0; i < count; i++) await context.sandbox.leaf!.tick!()
          return calls
        },
      },
    })
    await using owner = await Sandbox.create({ tools: [batch, leaf] })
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
    const owner = Sandbox.create({ tools: [tool({ name: 'market', actions: tools })] })
    tools.price = () => 99
    const sandbox = await owner
    try {
      const view = sandbox.scope({ tools: grants })
      grants.length = 0
      expect('close' in view).toBe(false)
      expect(view.capabilities).toStrictEqual({
        env: [],
        net: [],
        limits,
        tools: ['market'],
        languages: ['js'],
      })
      expect(await view.js.exec('text(2 * await tools.market.price())')).toStrictEqual({
        logs: [],
        output: [{ text: '42', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      const bare = view.scope({ tools: ['js'] })
      expect(bare.capabilities).toStrictEqual({
        env: [],
        net: [],
        limits,
        tools: [],
        languages: ['js'],
      })
      expect(await bare.js.exec('await tools.market.price()')).toStrictEqual({
        logs: [],
        output: [],
        status: 'denied',
        stored: {},
        tool: 'market.price',
      })
      expect(
        await view.js.exec('await Promise.all([tools.market.price(),tools.market.hidden()])'),
      ).toStrictEqual({
        logs: [],
        output: [],
        status: 'denied',
        stored: {},
        tool: 'market.hidden',
      })
      const source = 'await tools.market.price()'
      await expect(bare.js.exec(source, { tools: ['js', 'market'] })).rejects.toThrow(
        new Sandbox.HostError('denied'),
      )
      expect(await view.js.exec(source, { tools: ['js'] })).toStrictEqual({
        logs: [],
        output: [],
        status: 'denied',
        stored: {},
        tool: 'market.price',
      })
      const disabled = view.scope({ tools: [] })
      expect(disabled.capabilities).toStrictEqual({
        env: [],
        net: [],
        limits,
        tools: [],
        languages: [],
      })
      expect(() => disabled.scope({ tools: ['js'] })).toThrow(new Sandbox.HostError('denied'))
      expect(() => view.scope({ tools: ['js', 'js'] })).toThrow(
        new Sandbox.HostError('unsupported'),
      )
      await expect(view.js.exec(source, { tools: [] })).rejects.toThrow(
        new Sandbox.HostError('denied'),
      )
      await expect(disabled.js.exec(source)).rejects.toThrow(new Sandbox.HostError('denied'))
      await expect(
        // @ts-expect-error Reject unserved options before dispatch.
        view.js.exec('await tools.market.price()', { command: 'js' }),
      ).rejects.toThrow(new Sandbox.HostError('unsupported'))
      expect(calls).toStrictEqual([21])
    } finally {
      await sandbox.close()
    }
  })
})

describe('exec', () => {
  test('validates guest file requests before they reach the volume', async () => {
    await using box = await Sandbox.create({ files: { '/work/a': 'hello' } })
    const run = await box.js.exec(`
      const fs = tools.fs
      const seen = []
      async function r(f) {
        try { seen.push(await f()) } catch (e) { seen.push('E:' + e.message) }
      }
      await r(() => tools['fs.readFile'](5))
      await r(() => fs.readFile({ path: 1 }))
      await r(() => fs.readFile({ path: 'a', encoding: 'latin1' }))
      await r(() => fs.readFile({ path: 'a', range: { offset: -1, length: 1 } }))
      await r(() => fs.readFile({ path: 'a', range: null }))
      await r(() => fs.readFile({ path: 'a', range: { offset: 1, length: 3 }, encoding: 'utf8' }))
      await r(() => fs.readFile({ path: 'a', range: { offset: 4, length: 1 }, encoding: 'buffer' }))
      await r(() => fs.writeFile({ path: 'b', data: [256] }))
      await r(() => fs.writeFile({ path: 'b', data: { length: 1 } }))
      await r(() => fs.writeFile({ path: 'b', data: [104, 105] }))
      await r(() => fs.writeFile({ path: 'b', data: 'x', mode: 'merge' }))
      await r(() => fs.writeFile({ path: 'b', data: 'x', flag: 'r' }))
      await r(() => fs.writeFile({ path: 'n', data: 'n', flag: 'wx' }))
      await r(() => fs.writeFile({ path: 'b', data: 'x', flag: 'wx' }))
      await r(() => fs.writeFile({ path: 'c', data: 'x', mode: 'replace' }))
      await r(() => fs.writeFile({ path: 'b', data: 'yo', mode: 'replace' }))
      await r(() => fs.appendFile({ path: 'b', data: '!', flag: 'a+' }))
      await r(() => fs.rename({ path: 'b' }))
      await r(() => fs.copyFile('b', 'c'))
      await r(() => fs.cp('c', 'd'))
      await r(() => fs.truncate('d', 1))
      await r(() => fs.readFile('d', 'utf8'))
      await r(() => fs.mkdir('e/f', { recursive: true }))
      await r(() => fs.readdir('.'))
      await r(() => fs.rm('e', { recursive: true }))
      await r(() => fs.stat('b').then((stat) => [stat.mode, stat.size, stat.type]))
      const { file } = await fs.readText('c')
      await r(() => fs.writeText(file, 'bye').then((commit) => commit.status))
      text(JSON.stringify(seen))
    `)
    const failed = 'E:Tool failed'
    expect(run).toStrictEqual({
      logs: [],
      output: [
        {
          text: JSON.stringify([
            failed,
            failed,
            failed,
            failed,
            failed,
            'ell',
            [111],
            failed,
            failed,
            null,
            failed,
            failed,
            null,
            'E:EEXIST',
            'E:ENOENT',
            null,
            null,
            failed,
            null,
            null,
            null,
            'y',
            null,
            ['a', 'b', 'c', 'd', 'e', 'n'],
            null,
            [0o100644, 3, 'file'],
            'committed',
          ]),
          type: 'text',
        },
      ],
      status: 'ok',
      stored: {},
    })
    expect(await box.fs.readFile('b', 'utf8')).toBe('yo!')
    expect(await box.fs.readFile('c', 'utf8')).toBe('bye')
    expect(await box.fs.readdir('.')).toStrictEqual(['a', 'b', 'c', 'd', 'n'])
  })

  test('rejects malformed options and starts no work for an aborted signal', async () => {
    const calls: Json[] = []
    await using box = await Sandbox.create({
      tools: [tool({ name: 'log', actions: { add: (input) => calls.push(input) } })],
    })
    const unsupported = new Sandbox.HostError('unsupported')
    // @ts-expect-error Untyped callers can pass a non-string source.
    await expect(box.js.exec(1)).rejects.toThrow(unsupported)
    // @ts-expect-error The signal must be an AbortSignal.
    await expect(box.js.exec('', { signal: {} })).rejects.toThrow(unsupported)
    // @ts-expect-error The listener must be a function.
    await expect(box.js.exec('', { onEvent: 1 })).rejects.toThrow(unsupported)
    await expect(box.scope({ tools: [] }).js.exec('text(1)')).rejects.toThrow(
      new Sandbox.HostError('denied'),
    )
    const events: CellEvent[] = []
    const result = await box.js.exec('await tools.log.add(1)', {
      onEvent: (event) => events.push(event),
      signal: AbortSignal.abort(),
    })
    expect(result).toStrictEqual({ logs: [], output: [], status: 'cancelled', stored: {} })
    expect(events).toStrictEqual([])
    expect(calls).toStrictEqual([])
  })

  test('returns images between text in emission order', async () => {
    await using box = await Sandbox.create()
    const url = 'data:image/png;base64,AAAA'
    expect(
      await box.js.exec(`text('a'); image(${JSON.stringify(url)}, 'low'); text('b')`),
    ).toStrictEqual({
      logs: [],
      output: [
        { text: 'a', type: 'text' },
        { dataUrl: url, detail: 'low', type: 'image' },
        { text: 'b', type: 'text' },
      ],
      status: 'ok',
      stored: {},
    })
  })

  test('rejects object-first and duplicate source before execution', async () => {
    await using owner = await Sandbox.create()
    const session = owner.js.session.create()
    const stale = { source: 'globalThis.ran = true', typescript: false } as const
    try {
      for (const js of [owner.js, owner.scope({}).js, session]) {
        // @ts-expect-error Untyped callers must pass the source first.
        await expect(js.exec(stale)).rejects.toThrow()
        await expect(js.exec(stale.source, { ...stale, tools: ['js'] })).rejects.toThrow()
      }
      for (const js of [owner.js, session]) {
        // @ts-expect-error The manual API also rejects object-first calls.
        expect(() => js.spawn(stale)).toThrow()
        expect(() => js.spawn(stale.source, stale)).toThrow()
      }
      expect((await session.exec('text(typeof ran)')).output).toStrictEqual([
        { text: 'undefined', type: 'text' },
      ])
    } finally {
      session.close()
    }
  })

  test('runs fresh nested guests through a handler, a view and an automatic session', async () => {
    const saved = Promise.withResolvers<() => Promise<Sandbox.Result>>()
    const run = tool({
      name: 'run',
      actions: {
        async child(source: string, context) {
          const start = () => context.sandbox.js.exec(source)
          saved.resolve(start)
          return start()
        },
      },
    })
    await using owner = await Sandbox.create({ tools: [run], files: { '/work/a': 'ok' } })
    const child = `text(typeof globalThis.outer); text((await tools.fs.readText({path:'a'})).text)`
    const receipt = {
      status: 'ok',
      output: [
        { text: 'undefined', type: 'text' },
        { text: 'ok', type: 'text' },
      ],
      logs: [],
      stored: {},
    }
    expect(await owner.run.child(child)).toStrictEqual(receipt)
    await expect((await saved.promise)()).rejects.toMatchObject({ code: 'closed' })
    await expect(owner.scope({ tools: ['run'] }).run.child(child)).rejects.toMatchObject({
      code: 'denied',
    })
    const source = `globalThis.outer = 1
      text(await tools.js.exec(${JSON.stringify(child)}))
      text(await tools.run.child(${JSON.stringify(child)}))`
    // The guest reads the core's JSON, which names each output's type first.
    const guest = { ...receipt, output: receipt.output.map(({ text, type }) => ({ type, text })) }
    const output = Array.from({ length: 2 }, () => ({
      type: 'text',
      text: JSON.stringify(guest),
    }))
    expect(await owner.scope({}).js.exec(source)).toStrictEqual({
      logs: [],
      output,
      status: 'ok',
      stored: {},
    })
    const session = owner.js.session.create()
    try {
      expect(await session.exec(source)).toStrictEqual({
        logs: [],
        output,
        status: 'ok',
        stored: {},
      })
      const denied = {
        status: 'denied',
        tool: 'fs.readText',
        output: [{ type: 'text', text: 'undefined' }],
        logs: [],
        stored: {},
      }
      const text = JSON.stringify(denied)
      expect((await session.exec(source, { tools: ['js', 'run'] })).output).toStrictEqual([
        { type: 'text', text },
        { type: 'text', text },
      ])
    } finally {
      session.close()
    }
  })

  test('validates nested options before siblings run and shares the action budget', async () => {
    let count = 0
    const counter = tool({ name: 'counter', actions: { tick: () => ++count } })
    await using owner = await Sandbox.create({ tools: [counter] })
    for (const options of ['{ signal: {} }', '{ limits: {fuel: 0} }', '{tools: [42]}']) {
      const source = `await Promise.all([tools.counter.tick(), tools.js.exec('', ${options})])`
      expect((await owner.js.exec(source)).status).toBe('failed')
    }
    expect(count).toBe(0)
    const source = `const child = await tools.js.exec('await tools.counter.tick()')
      text(child.status)
      await Promise.all(Array.from({length:255}, () => tools.counter.tick()))`
    expect(await owner.js.exec(source)).toStrictEqual({
      limit: 'operations',
      logs: [],
      output: [{ text: 'ok', type: 'text' }],
      status: 'limited',
      stored: {},
    })
    expect(count).toBe(1)
  })

  test('charges every nested action level, including calls back into JavaScript', async () => {
    const bridge = tool({
      name: 'bridge',
      actions: {
        async enter(left: number, context) {
          const source = left ? `text(await tools.bridge.enter(${left - 1}))` : 'text(42)'
          const child = await context.sandbox.js.exec(source)
          if (child.status === 'limited') return child.limit
          const event = child.output[0]
          return event?.type === 'text' ? event.text : 'failed'
        },
      },
    })
    await using owner = await Sandbox.create({ tools: [bridge] })
    expect(await owner.bridge.enter(7)).toBe('42')
    expect(await owner.bridge.enter(8)).toBe('operations')
  })

  test('bounds output across sibling guests and returns exact child limits', async () => {
    const bridge = tool({
      name: 'bridge',
      actions: {
        async fill(_, context) {
          for (let i = 0; i < 17; i++) {
            const result = await context.sandbox.js.exec(`text('x'.repeat(1048576))`)
            if (result.status !== 'ok') return { i, result }
          }
          return null
        },
      },
    })
    await using owner = await Sandbox.create({ tools: [bridge] })
    expect(await owner.bridge.fill(null)).toStrictEqual({
      i: 16,
      result: { status: 'limited', limit: 'outputBytes', logs: [], output: [], stored: {} },
    })
    for (const limit of ['fuel', 'memoryBytes']) {
      const source = `text(await tools.js.exec('text(1)', { limits: {fuel: 1} }))`
      const options = limit === 'fuel' ? {} : { limits: { memoryBytes: 2 << 20 } }
      const text = JSON.stringify({ status: 'limited', limit, output: [], logs: [], stored: {} })
      expect((await owner.js.exec(source, options)).output).toStrictEqual([{ text, type: 'text' }])
    }
  })

  test('revocation cancels a nested wait without closing a sibling', async () => {
    const waiting = Promise.withResolvers<AbortSignal>()
    const gate = tool({
      name: 'gate',
      actions: {
        async hold(_, context) {
          waiting.resolve(context.signal)
          await new Promise((resolve) =>
            context.signal.addEventListener('abort', resolve, { once: true }),
          )
          return null
        },
      },
    })
    await using owner = await Sandbox.create({ tools: [gate] })
    const branch = owner.scope({})
    const run = branch.js.exec(`await tools.js.exec('await tools.gate.hold()')`)
    const signal = await waiting.promise
    branch.revoke()
    expect(await run).toStrictEqual({ logs: [], output: [], status: 'cancelled', stored: {} })
    expect(signal.aborted).toBe(true)
    expect((await owner.js.exec('')).status).toBe('ok')
  })

  test('stops at the cumulative action limit before dispatching a partial batch', async () => {
    let count = 0
    await using sandbox = await Sandbox.create({
      tools: [tool({ name: 'counter', actions: { next: () => ++count } })],
    })
    for (const n of [256, 255]) {
      count = 0
      const result = await sandbox.js.exec(`
          for (let i = 0; i < ${n}; i++) await tools.counter.next()
          text('before')
          try {
            await Promise.all(Array.from({ length: ${257 - n} }, () => tools.counter.next()))
          } catch {}
          text('after')
        `)
      expect(result).toStrictEqual({
        limit: 'operations',
        logs: [],
        output: [{ text: 'before', type: 'text' }],
        status: 'limited',
        stored: {},
      })
      expect(count).toBe(n)
    }
  })

  test('checks pending calls before dispatch and keeps prior output', async () => {
    let count = 0
    const sandbox = await Sandbox.create({
      tools: [tool({ name: 'counter', actions: { next: () => ++count } })],
    })
    try {
      expect(
        await sandbox.js.exec(
          `text(1);await Promise.all(Array.from({length:257},()=>tools.counter.next()))`,
        ),
      ).toStrictEqual({
        limit: 'operations',
        logs: [],
        output: [{ text: '1', type: 'text' }],
        status: 'limited',
        stored: {},
      })
      expect(
        await sandbox.js.exec(
          `text(Math.max(...await Promise.all(Array.from({length:256},()=>tools.counter.next()))))`,
        ),
      ).toStrictEqual({
        logs: [],
        output: [{ text: '256', type: 'text' }],
        status: 'ok',
        stored: {},
      })
    } finally {
      await sandbox.close()
    }
  })

  test('each run starts with fresh globals on the host clock and a fresh seed', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const source = 'text([typeof x, Date.now(), Math.random()]); globalThis.x = 1'
    const before = Date.now()
    const read = async () => {
      const [item] = (await sandbox.js.exec(source)).output
      return item?.type === 'text' ? JSON.parse(item.text) : []
    }
    const [first, second] = [await read(), await read()]
    expect(first[0]).toBe('undefined')
    expect(second[0]).toBe('undefined')
    expect(first[1]).toBeGreaterThanOrEqual(before)
    expect(second[1]).toBeLessThanOrEqual(Date.now())
    expect(first[2]).not.toBe(second[2])
  })

  test('fires timers in fresh and nested runs, and drops an unfired timer', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    expect(
      await sandbox.js.exec(`
        setTimeout(() => text('late'), 50)
        await new Promise((resolve) => setTimeout(resolve, 1))
        text('fired')
        const child = await tools.js.exec(
          "await new Promise((resolve) => setTimeout(resolve, 1)); text('nested')",
        )
        text(child.status + ':' + child.output[0].text)
      `),
    ).toStrictEqual({
      // The run ends once no promise remains pending, so the 50 ms timer never prints.
      logs: [],
      output: [
        { text: 'fired', type: 'text' },
        { text: 'ok:nested', type: 'text' },
      ],
      status: 'ok',
      stored: {},
    })
  })

  test('every run reads the sandbox clock and random sources', async () => {
    await using sandbox = await Sandbox.create({
      clock: { monotonic: () => 22, wall: () => 111 },
      random: { bytes: (n) => new Uint8Array(n), number: () => 0.25 },
      tools: [javascript({ lib: ['node'] })],
    })
    const source = 'text([Date.now(), new Date().getTime(), performance.now(), Math.random()])'
    const output = [{ text: '[111,111,0,0.25]', type: 'text' }]
    expect(await sandbox.js.exec(source)).toStrictEqual({
      logs: [],
      output,
      status: 'ok',
      stored: {},
    })
    expect(sandbox.js.spawn(source).state.events).toStrictEqual(output)
    const session = sandbox.js.session.create()
    try {
      expect(await session.exec(source)).toStrictEqual({
        logs: [],
        output,
        status: 'ok',
        stored: {},
      })
    } finally {
      session.close()
    }
    const nested = await sandbox.js
      .exec(`const child = await tools.js.exec(${JSON.stringify(source)})
      text(child.output[0].text)`)
    expect(nested.output).toStrictEqual(output)
  })

  test('never rounds a cell budget up or down to unlimited', async () => {
    await using small = await Sandbox.create({ limits: { fuel: 19_999 }, tools: [javascript()] })
    const source = 'text(42)'
    expect((await small.js.exec(source)).status).toBe('ok')
    const limit = expect.objectContaining({ code: 'limit' })
    expect(() => small.js.spawn(source)).toThrow(limit)
    expect(() => small.js.session.create()).toThrow(limit)

    await using sandbox = await Sandbox.create({
      limits: { fuel: 20_000 },
      tools: [javascript()],
    })
    expect(sandbox.js.spawn(source).state.status).toBe('ok')
  })

  test('distinguishes guest exceptions from real fuel and heap limits', async () => {
    const sandbox = await Sandbox.create({ limits: { fuel: 100_000 }, tools: [javascript()] })
    try {
      const view = sandbox.scope({ limits: { memoryBytes: 2 << 20 } })
      for (const limits of [
        { fuel: 0 },
        { fuel: 100_001 },
        { memoryBytes: (2 << 20) - 1 },
        { memoryBytes: (2 << 20) + 1 },
      ])
        await expect(view.js.exec('text(1)', { limits })).rejects.toThrow(
          new Sandbox.HostError('limit'),
        )
      // A guest exception that imitates a limit message stays a failure with its own text.
      for (const [source, message] of [
        ["throw 'the cell ran past its step budget'", 'the cell ran past its step budget'],
        ["throw new InternalError('out of memory')", 'InternalError: out of memory'],
      ])
        expect(await view.js.exec(source!)).toMatchObject({
          error: { message },
          logs: [],
          output: [],
          status: 'failed',
          stored: {},
        })
      for (const fuel of [1, 21_000])
        expect(await view.js.exec('for(;;){}', { limits: { fuel } })).toStrictEqual({
          limit: 'fuel',
          logs: [],
          output: [],
          status: 'limited',
          stored: {},
        })
      expect(await view.js.exec('let a=[];for(;;)a.push(new Array(1000).fill(100))')).toStrictEqual(
        { limit: 'memoryBytes', logs: [], output: [], status: 'limited', stored: {} },
      )
    } finally {
      await sandbox.close()
    }
  })

  test('grows the heap past its first size up to memoryBytes, and reuses it', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    // Decoding base64 allocates twice in one instruction. About 8 MB of live arrays and a
    // 12 MiB store follow, past the heap's first few MiB.
    const source = `const decoded = Uint8Array.fromBase64('AAAA'.repeat(1 << 20))
      const rows = []
      for (let i = 0; i < 2000; i++) rows.push(new Array(500).fill(i))
      const bytes = new Uint8Array(12 << 20)
      bytes[bytes.length - 1] = 7
      text([rows.length, rows[1999][499], bytes.at(-1), decoded.length])`
    for (let run = 0; run < 2; run++)
      expect((await sandbox.js.exec(source)).output).toStrictEqual([
        { text: '[2000,1999,7,3145728]', type: 'text' },
      ])
    expect(await sandbox.js.exec(source, { limits: { memoryBytes: 8 << 20 } })).toStrictEqual({
      limit: 'memoryBytes',
      logs: [],
      output: [],
      status: 'limited',
      stored: {},
    })
  })
})

describe('tool', () => {
  test('returns a synchronous action value without await', async () => {
    const saved: string[] = []
    const bytes = tool({
      actions: {
        later: async () => 1,
        put(input) {
          if (typeof input !== 'string') throw new TypeError('text')
          return saved.push(input) - 1
        },
      },
      name: 'bytes',
      sync: true,
    })
    await using box = await Sandbox.create({ tools: [javascript({ lib: ['node'] }), bytes] })
    const run = await box.js.exec(`
      const first = tools.bytes.put('a')
      const second = tools.bytes.put('b')
      let failed
      try { tools.bytes.put(1) } catch (error) { failed = error.message }
      let later
      try { tools.bytes.later() } catch (error) { later = error.message }
      text(JSON.stringify([first, second, failed, later]))
    `)
    expect(run.output).toStrictEqual([{ text: '[0,1,"Tool failed","Tool failed"]', type: 'text' }])
    expect(saved).toStrictEqual(['a', 'b'])
    expect(await box.bytes.put('host')).toBe(2)
    // A session turn that names its tools loses the synchronous ones too.
    const session = box.js.session.create()
    try {
      const narrowed = await session.exec(`text(String(tools.bytes.put('c')))`, {
        tools: ['js'],
      })
      expect(narrowed.status).toBe('failed')
      const full = await session.exec(`text(String(tools.bytes.put('d')))`)
      expect(full.output).toStrictEqual([{ text: '3', type: 'text' }])
    } finally {
      session.close()
    }
    expect(saved).toStrictEqual(['a', 'b', 'host', 'd'])
    await using plain = await Sandbox.create({ tools: [javascript(), bytes] })
    const refused = await plain.js.exec(`tools.bytes.put('e')`)
    expect(refused).toMatchObject({
      error: { message: 'TypeError: bytes.put is synchronous and needs the web or node library' },
      status: 'failed',
    })
  })
})

describe('action', () => {
  test('parses input with a schema before the handler runs', async () => {
    const seen: unknown[] = []
    const market = tool({
      actions: {
        // A plain handler's ActionError reaches the guest verbatim, unlike other throws.
        closed: () => {
          throw new Errors.ActionError('Market closed')
        },
        quote: {
          input: z.object({ symbol: z.string(), units: z.number().int().positive() }),
          run: (input) => {
            seen.push(input)
            return input.units * 21
          },
        },
      },
      name: 'market',
    })
    await using box = await Sandbox.create({ tools: [market] })
    const run = await box.js.exec(`
      const reasons = []
      for (const input of [{ symbol: 'A', units: 2 }, { symbol: 'A', units: 1.5 }, { units: 2 }]) {
        try { reasons.push(await tools.market.quote(input)) } catch (error) { reasons.push(error.message) }
      }
      try { await tools.market.closed() } catch (error) { reasons.push(error.message) }
      text(JSON.stringify(reasons))
    `)
    expect(JSON.parse(run.output[0]?.type === 'text' ? run.output[0].text : '[]'))
      .toMatchInlineSnapshot(`
        [
          42,
          "units: Invalid input: expected int, received number",
          "symbol: Invalid input: expected string, received undefined",
          "Market closed",
        ]
      `)
    expect(seen).toStrictEqual([{ symbol: 'A', units: 2 }])
    await expect(box.market.quote({ symbol: 'B', units: 0 } as never)).rejects.toThrow(
      Errors.ActionError,
    )
  })
})

describe('declarations', () => {
  // Type-check guest source against the declarations with the package's TypeScript.
  function check(declarations: string, source: string) {
    using dir = nodeFs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-declarations-'))
    const compilerOptions = {
      lib: ['esnext'],
      module: 'esnext',
      noEmit: true,
      strict: true,
      target: 'esnext',
      types: [],
    }
    nodeFs.writeFileSync(path.join(dir.path, 'tools.d.ts'), declarations)
    nodeFs.writeFileSync(path.join(dir.path, 'guest.ts'), source)
    nodeFs.writeFileSync(
      path.join(dir.path, 'tsconfig.json'),
      JSON.stringify({ compilerOptions, files: ['tools.d.ts', 'guest.ts'] }),
    )
    const tsc = path.resolve('node_modules/.bin/tsc')
    const result = child.spawnSync(tsc, ['-p', dir.path], { encoding: 'utf8' })
    return result.status === 0 ? 'ok' : result.stdout
  }

  test("declare search, whose calls type-check and find the view's actions", async () => {
    const slack = tool({
      actions: {
        list_users: { description: "Lists the workspace's users.", run: () => [] },
        post_message: {
          description: 'Posts a message to a channel.',
          input: z.object({ channel: z.string(), text: z.string() }),
          run: () => 'sent',
        },
      },
      name: 'slack',
    })
    await using sandbox = await Sandbox.create({ tools: [slack, search()] })
    const guest = `const found = await search('post message')
const page = await tools.search({ limit: 1, namespace: 'slack', offset: 1 })
const next: number | undefined = page.next?.offset
text([found.items[0]?.signature, page.items.map((item) => item.path), page.remaining, next])`
    const header = 'export {}\ndeclare function text(value: unknown): void\n'
    expect(check(await sandbox.declarations(), header + guest)).toBe('ok')
    expect(check(await sandbox.declarations(), `${header}await search({ query: 1 })`)).toContain(
      'TS2322',
    )
    const run = await sandbox.js.exec(guest)
    expect(run.output).toStrictEqual([
      {
        text:
          '["tools.slack.post_message(input: { channel: string; text: string; }): Promise<unknown>",' +
          '["tools.slack.post_message"],0,null]',
        type: 'text',
      },
    ])
    // A view without the name leaves `search` to the host, and a custom tool cannot take it.
    const narrow = sandbox.scope({ tools: ['js', 'slack'] })
    expect((await narrow.js.exec('await search()')).status).toBe('failed')
    await expect(
      Sandbox.create({ tools: [tool({ actions: { a: () => 1 }, name: 'search' }), search()] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
  })

  test('declare the guest API a real cell runs, and a type checker rejects a wrong call', async () => {
    await using sandbox = await Sandbox.create({
      tools: [
        tool({
          actions: {
            quote: {
              description: 'Returns the price of `units` units.',
              input: z.object({ units: z.number().int() }),
              run: (input) => input.units * 21,
            },
          },
          name: 'market',
        }),
      ],
    })
    const declarations = await sandbox.declarations()
    expect(declarations).toContain(`  market: {
    /** Returns the price of \`units\` units. */
    quote(input: { units: number; }): Promise<unknown>;
  };
};
`)
    // The checker reads the guest as a module that declares the cell's \`text\` global.
    const header = 'export {}\ndeclare function text(value: unknown): void\n'
    const guest = `await tools.fs.mkdir('report', { recursive: true })
await tools.fs.writeFile('report/a.txt', 'one\\ntwo\\n')
await tools.fs.appendFile('report/a.txt', new Uint8Array([51]))
const window = await tools.fs.readText('report/a.txt', { startLine: 2 })
const edited = await tools.fs.edit(window.file, { newText: 'TWO', oldText: 'two' })
const written = await tools.fs.writeText('report/b.txt', 'b')
await tools.fs.copyFile('report/b.txt', 'report/c.txt', { exclusive: true })
await tools.fs.cp('report/c.txt', 'report/d.txt')
await tools.fs.rename('report/d.txt', 'report/e.txt')
await tools.fs.truncate('report/e.txt', 0)
await tools.fs.access('report/a.txt')
await tools.fs.chmod('report/a.txt', 0o755)
const { mode, nlink, size, type } = await tools.fs.stat('report/a.txt')
const names: string[] = await tools.fs.readdir('report')
const typed = await tools.fs.readdir('report', { withFileTypes: true })
const bytes: Uint8Array = await tools.fs.readFile('report/a.txt')
const content: string = await tools.fs.readFile('report/a.txt', 'utf8')
const found: string[] = await tools.fs.glob('report/*.txt')
const real: string = await tools.fs.realpath('report')
await tools.fs.symlink('a.txt', 'report/l')
const target: string = await tools.fs.readlink('report/l')
await tools.fs.unlink('report/e.txt')
const temporary = await tools.fs.mkdtemp('tmp-')
await tools.fs.rm(temporary, { recursive: true })
await tools.fs.rm('report', { recursive: true })
const run = await tools.js.exec('text(6 * 7)', { tools: ['fs', 'js'] })
const answer = run.status === 'ok' && run.output[0]?.type === 'text' ? run.output[0].text : ''
const quote = await tools.market.quote({ units: 2 })
text(JSON.stringify([window.text, edited.status, written.status, { mode, nlink, size, type },
  names, typed.map((entry) => entry.type), bytes.length, content, found.length, real, answer,
  quote, target]))
`
    expect(check(declarations, header + guest)).toBe('ok')
    expect(await sandbox.js.exec(guest)).toStrictEqual({
      logs: [],
      output: [
        {
          text: JSON.stringify([
            'two\n3',
            'committed',
            'committed',
            { mode: 0o100755, nlink: 1, size: 9, type: 'file' },
            ['a.txt', 'b.txt', 'c.txt', 'e.txt'],
            ['file', 'file', 'file', 'file'],
            9,
            'one\nTWO\n3',
            4,
            '/work/report',
            '42',
            42,
            'a.txt',
          ]),
          type: 'text',
        },
      ],
      status: 'ok',
      stored: {},
    })
    const wrong = `export {}
await tools.market.quote({ units: '2' })
await tools.fs.readText(1)
`
    const errors = check(declarations, wrong)
    expect(errors).toContain(
      "guest.ts(2,28): error TS2322: Type 'string' is not assignable to type 'number'.",
    )
    expect(errors).toContain('guest.ts(3,25): error TS2345')
  })

  test('declare only granted tools, and an action without a schema takes any input', async () => {
    await using sandbox = await Lite.create({
      tools: [
        tool({ actions: { price: () => 21 }, name: 'market' }),
        tool({
          actions: { track: { description: 'Plays.', run: () => null } },
          name: 'music',
          sync: true,
        }),
      ],
    })
    expect(await sandbox.declarations()).toBe(`declare const tools: {
  market: {
    price(input?: unknown): Promise<unknown>;
  };
  music: {
    /** Plays. */
    track(input?: unknown): unknown;
  };
};
`)
    const view = sandbox.scope({ tools: ['music'] })
    expect(await view.declarations()).toBe(`declare const tools: {
  music: {
    /** Plays. */
    track(input?: unknown): unknown;
  };
};
`)
    expect(await sandbox.scope({ tools: [] }).declarations()).toBe('declare const tools: {};\n')
    // 127 nested arrays is serde_json's limit, which the shared renderer keeps.
    const nested = (depth: number): unknown[] => {
      const root: unknown[] = []
      let inner = root
      for (let level = 1; level < depth; level++) inner.push((inner = []))
      return root
    }
    const deep = (depth: number) => ({
      '~standard': {
        jsonSchema: { input: () => ({ enum: nested(depth) }) },
        validate: (value: unknown) => ({ value }),
        vendor: 'test',
        version: 1 as const,
      },
    })
    for (const [depth, outcome] of [
      [126, 'resolves'],
      [127, 'rejects'],
    ] as const) {
      // The core renders each schema when the sandbox opens, so a deep one refuses creation.
      const nesting = Lite.create({
        tools: [
          tool({
            actions: { quote: { input: deep(depth), run: () => 0 } },
            name: 'market',
          }),
        ],
      })
      if (outcome === 'resolves') {
        await using created = await nesting
        await expect(created.declarations()).resolves.toContain('quote(input: ')
      } else await expect(nesting).rejects.toThrow(new Sandbox.HostError('unsupported'))
    }
    await expect(
      Lite.create({ tools: [tool({ actions: { price: () => 21 }, name: 'declarations' })] }),
    ).rejects.toThrow(new Sandbox.HostError('unsupported'))
  })
})

describe('close', () => {
  test('owner disposal invalidates sessions and suspended cells, even through saved methods', async () => {
    const sandbox = await Sandbox.create({ tools: [javascript()] })
    const { spawn, session } = sandbox.js
    const cell = spawn('await tools.wait()')
    const realm = session.create()
    const turn = realm.spawn('await tools.wait()')
    expect(cell.state.status).toBe('waiting')
    expect(turn.state.status).toBe('waiting')
    expect('session' in sandbox.scope({}).js).toBe(false)
    await sandbox.close()
    expect(() => spawn('')).toThrow('closed')
    expect(() => session.create()).toThrow('closed')
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => turn.resolve({ id: 1, value: 42 })).toThrow('closed')
    expect(() => realm.spawn('')).toThrow('closed')
  })

  test('await using revokes a view when its owner leaves scope', async () => {
    async function openView() {
      await using sandbox = await Sandbox.create({ tools: [javascript()] })
      return sandbox.scope({})
    }

    const view = await openView()
    expect(Symbol.asyncDispose in view).toBe(false)
    await expect(view.js.exec('text(1)')).rejects.toThrow(new Sandbox.HostError('closed'))
  })

  test('cancel interrupts one wait, close interrupts the other and revokes all views', async () => {
    const started = Promise.withResolvers<void>()
    // The two runs reach the tool in either order, so each keys its signal by name.
    const signals: Record<string, AbortSignal> = {}
    const aborted = () => [signals.one?.aborted, signals.two?.aborted]
    const sandbox = await Sandbox.create({
      tools: [
        tool({
          name: 'gate',
          actions: {
            hold: (name, options) => {
              signals[String(name)] = options.signal
              if (Object.keys(signals).length === 2) started.resolve()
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
      const one = view.js.exec("await tools.gate.hold('one')", { signal: controller.signal })
      const two = sandbox.js.exec("await tools.gate.hold('two')")
      await started.promise
      controller.abort()
      expect(await one).toStrictEqual({ logs: [], output: [], status: 'cancelled', stored: {} })
      expect(aborted()).toStrictEqual([true, false])
      await sandbox.close()
      expect(await two).toStrictEqual({ logs: [], output: [], status: 'cancelled', stored: {} })
      expect(aborted()).toStrictEqual([true, true])
      await expect(view.js.exec('')).rejects.toThrow(new Sandbox.HostError('closed'))
      expect(() => view.scope({})).toThrow(new Sandbox.HostError('closed'))
    } finally {
      await sandbox.close()
    }
  })
})
