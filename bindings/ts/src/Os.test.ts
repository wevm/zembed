/** Drive the installed JavaScript interpreter through its owner and narrower views. @module */
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { javascript } from 'zembed/programs'

describe('create', () => {
  test('defaults grant JavaScript without tools and lite requires explicit registration', async () => {
    await using full = await Os.create()
    await using defaults = await Os.create({ programs: [] })
    await using explicit = await Lite.create({ programs: [javascript()] })
    const source = 'text(42)'
    for (const os of [full, defaults, explicit]) {
      expect(os.capabilities).toStrictEqual({ hostTools: [], languages: ['js'] })
      expect(await os.js.exec({ source })).toStrictEqual({
        code: 0,
        output: [{ text: '42', type: 'text' }],
        status: 'exited',
      })
    }
    await using empty = await Lite.create()
    const denied = new Os.HostError('denied')
    expect(empty.capabilities).toStrictEqual({ hostTools: [], languages: [] })
    expect(() => empty.scope({ programs: ['js'] })).toThrow(denied)
    await expect(empty.js.exec({ source })).rejects.toThrow(denied)
    expect(() => empty.js.spawn({ source })).toThrow(denied)
    expect(() => empty.js.session.create()).toThrow(denied)
    expect(() => empty.js.restore({ snapshot: new Uint8Array() })).toThrow(denied)
    await empty.close()
    expect(() => empty.scope({})).toThrow(new Lite.HostError('closed'))
  })

  test('registration grants the named tool and nothing else', async () => {
    const os = await Os.create({ programs: [javascript({ tools: { price: () => 21 } })] })
    try {
      expect(os.capabilities).toStrictEqual({ hostTools: ['price'], languages: ['js'] })
      expect(await os.js.exec({ source: 'text(await tools.price())' })).toStrictEqual({
        code: 0,
        output: [{ text: '21', type: 'text' }],
        status: 'exited',
      })
      expect(await os.js.exec({ source: 'await tools.other()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(() => os.scope({ tools: ['other'] })).toThrow(new Os.HostError('denied'))
    } finally {
      await os.close()
    }
  })

  test('rejects duplicate programs and unsupported options', async () => {
    await expect(Os.create({ programs: [javascript(), javascript()] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    // @ts-expect-error The host cannot add a filesystem to a fresh run.
    await expect(Os.create({ mounts: {}, programs: [javascript()] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    // @ts-expect-error The program cannot grant itself host files.
    expect(() => javascript({ mounts: {} })).toThrow(new Os.HostError('unsupported'))
    // @ts-expect-error Never silently ignore an obsolete restriction.
    await expect(Os.create({ permissions: {}, programs: [javascript()] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    await expect(Os.create({ programs: [javascript({ tools: { '': () => 1 } })] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
  })
})

describe('scope', () => {
  test('captures registration and checks a whole batch before dispatch', async () => {
    const grants = ['price']
    const calls: number[] = []
    const tools = {
      price: () => {
        calls.push(21)
        return 21
      },
    }
    const owner = Os.create({ programs: [javascript({ tools })] })
    tools.price = () => 99
    const os = await owner
    try {
      const view = os.scope({ tools: grants })
      grants.length = 0
      expect('close' in view).toBe(false)
      expect(view.capabilities).toStrictEqual({ hostTools: ['price'], languages: ['js'] })
      expect(await view.js.exec({ source: 'text(2 * await tools.price())' })).toStrictEqual({
        code: 0,
        output: [{ text: '42', type: 'text' }],
        status: 'exited',
      })
      const bare = view.scope({ tools: [] })
      expect(bare.capabilities).toStrictEqual({ hostTools: [], languages: ['js'] })
      expect(await bare.js.exec({ source: 'await tools.price()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(
        await view.js.exec({ source: 'await Promise.all([tools.price(),tools.hidden()])' }),
      ).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const source = 'await tools.price()'
      await expect(bare.js.exec({ source, tools: ['price'] })).rejects.toThrow(
        new Os.HostError('denied'),
      )
      expect(await view.js.exec({ source, tools: [] })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const disabled = view.scope({ programs: [] })
      expect(disabled.capabilities).toStrictEqual({ hostTools: ['price'], languages: [] })
      expect(() => disabled.scope({ programs: ['js'] })).toThrow(new Os.HostError('denied'))
      expect(() => view.scope({ programs: ['js', 'js'] })).toThrow(new Os.HostError('unsupported'))
      await expect(view.js.exec({ programs: [], source })).rejects.toThrow(
        new Os.HostError('denied'),
      )
      await expect(disabled.js.exec({ source })).rejects.toThrow(new Os.HostError('denied'))
      // @ts-expect-error Reject unserved options before dispatch.
      await expect(view.js.exec({ command: 'js', source: 'await tools.price()' })).rejects.toThrow(
        new Os.HostError('unsupported'),
      )
      expect(calls).toStrictEqual([21])
    } finally {
      await os.close()
    }
  })
})

describe('exec', () => {
  test('checks pending calls before dispatch and keeps prior output', async () => {
    let count = 0
    const os = await Os.create({
      programs: [javascript({ tools: { next: () => ++count } })],
    })
    try {
      expect(
        await os.js.exec({
          source: `text(1);await Promise.all(Array.from({length:257},()=>tools.next()))`,
        }),
      ).toStrictEqual({
        limit: 'operations',
        output: [{ text: '1', type: 'text' }],
        status: 'limited',
      })
      expect(
        await os.js.exec({
          source: `text(Math.max(...await Promise.all(Array.from({length:256},()=>tools.next()))))`,
        }),
      ).toStrictEqual({ code: 0, output: [{ text: '256', type: 'text' }], status: 'exited' })
    } finally {
      await os.close()
    }
  })

  test('each run starts with fresh globals, zero clocks and the same seed', async () => {
    const os = await Os.create({ programs: [javascript()] })
    try {
      const source =
        'text([typeof x,Date.now(),performance.now(),performance.timeOrigin]);text(Math.random());globalThis.x=1'
      const first = await os.js.exec({ source })
      expect(first.output[0]).toStrictEqual({ text: '["undefined",0,0,0]', type: 'text' })
      expect(await os.js.exec({ source })).toStrictEqual(first)
      expect(await os.js.exec({ source: 'await new Promise(r=>setTimeout(r,1))' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
    } finally {
      await os.close()
    }
  })

  test('only sessions and manual cells inherit the registered clock', async () => {
    await using os = await Os.create({
      programs: [
        javascript({
          lib: ['node'],
          sandbox: { clock: { monotonic: () => 22, wall: () => 111 } },
        }),
      ],
    })
    const source = 'text([Date.now(),performance.now()])'
    expect(await os.js.exec({ source })).toStrictEqual({
      code: 0,
      output: [{ text: '[0,0]', type: 'text' }],
      status: 'exited',
    })
    const session = os.js.session.create()
    const cell = os.js.spawn({ source })
    const output = [{ text: '[111,22]', type: 'text' }]
    expect(cell.state.events).toStrictEqual(output)
    expect(await session.exec({ source })).toStrictEqual({ output, status: 'done', stored: {} })
  })

  test('never rounds a cell budget up or down to unlimited', async () => {
    await using small = await Os.create({ limits: { fuel: 19_999 }, programs: [javascript()] })
    const source = 'text(42)'
    expect((await small.js.exec({ source })).status).toBe('exited')
    expect(() => small.js.spawn({ source })).toThrow(new Os.HostError('limit'))
    expect(() => small.js.session.create()).toThrow(new Os.HostError('limit'))

    await using os = await Os.create({ limits: { fuel: 20_000 }, programs: [javascript()] })
    expect(os.js.spawn({ source }).state.status).toBe('done')
    expect(() => os.js.session.create({ limits: { maxChecks: 2 } })).toThrow('policy')
  })

  test('distinguishes guest exceptions from real fuel and heap limits', async () => {
    const os = await Os.create({ limits: { fuel: 100_000 }, programs: [javascript()] })
    try {
      const view = os.scope({ limits: { memoryBytes: 2 << 20 } })
      for (const limits of [
        { fuel: 0 },
        { fuel: 100_001 },
        { memoryBytes: (2 << 20) - 1 },
        { memoryBytes: (2 << 20) + 1 },
      ])
        await expect(view.js.exec({ limits, source: 'text(1)' })).rejects.toThrow(
          new Os.HostError('limit'),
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
      await os.close()
    }
  })
})

describe('close', () => {
  test('owner disposal invalidates sessions and suspended cells, even through saved methods', async () => {
    const os = await Os.create({ programs: [javascript()] })
    const { spawn, session } = os.js
    const cell = spawn({ source: 'await tools.wait()' })
    const realm = session.create()
    const turn = realm.spawn({ source: 'await tools.wait()' })
    expect(cell.state.status).toBe('waiting')
    expect(turn.state.status).toBe('waiting')
    expect('session' in os.scope({}).js).toBe(false)
    await os.close()
    expect(() => spawn({ source: '' })).toThrow('closed')
    expect(() => session.create()).toThrow('closed')
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => turn.resolve({ id: 1, value: 42 })).toThrow('closed')
    expect(() => realm.spawn({ source: '' })).toThrow('closed')
  })

  test('await using revokes a view when its owner leaves scope', async () => {
    async function openView() {
      await using os = await Os.create({ programs: [javascript()] })
      return os.scope({})
    }

    const view = await openView()
    expect(Symbol.asyncDispose in view).toBe(false)
    await expect(view.js.exec({ source: 'text(1)' })).rejects.toThrow(new Os.HostError('closed'))
  })

  test('cancel interrupts one wait, close interrupts the other and revokes all views', async () => {
    const started = Promise.withResolvers<void>()
    const signals: AbortSignal[] = []
    const os = await Os.create({
      programs: [
        javascript({
          tools: {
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
    const view = os.scope({})
    const controller = new AbortController()
    try {
      const one = view.js.exec({ signal: controller.signal, source: 'await tools.hold()' })
      const two = os.js.exec({ source: 'await tools.hold()' })
      await started.promise
      controller.abort()
      expect(await one).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, false])
      await os.close()
      expect(await two).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, true])
      await expect(view.js.exec({ source: '' })).rejects.toThrow(new Os.HostError('closed'))
      expect(() => view.scope({})).toThrow(new Os.HostError('closed'))
    } finally {
      await os.close()
    }
  })
})
