/**
 * Drives real JavaScript and TypeScript modules through the public wasm host.
 * @module
 */
import * as Fs from 'node:fs/promises'
import { type Cell, Runtime } from 'zembed'

function resume(cell: Cell) {
  for (let i = 0; i < 1000 && cell.state.status === 'paused'; i++) cell.proceed()
  return cell.state
}

describe('create', () => {
  test('selects the syntax and keeps cells independent on one supplied module', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-ts.wasm', import.meta.url))
    const runtime = await Runtime.create({ module: await WebAssembly.compile(bytes) })
    const cell = runtime.start({
      language: 'ts',
      source: `const n:number=await tools.get(); text(n)`,
    })
    try {
      expect(await runtime.run({ source: `text(load('x'))`, stored: { x: 9 } })).toStrictEqual({
        output: [{ type: 'text', text: '9' }],
        status: 'done',
        stored: { x: 9 },
      })
      expect(cell.resolve({ id: 1, value: 42 })).toStrictEqual({
        events: [{ type: 'text', text: '42' }],
        pending: [],
        status: 'done',
      })
    } finally {
      cell.close()
    }
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => runtime.restore({ snapshot: new Uint8Array(10) })).toThrow('snapshot')
  })
})

describe('start', () => {
  test('distinguishes missing inputs from null without treating tools as a promise', async () => {
    const runtime = await Runtime.create()
    const cell = runtime.start({
      source: `await tools; await Promise.all([tools.t(null), tools.t(), tools.t(undefined)])`,
    })
    try {
      const call = { type: 'tool', input: null, name: 't' }
      const pending = [
        { ...call, id: 1 },
        { ...call, id: 2, omitted: true },
        { ...call, id: 3, omitted: true },
      ]
      expect(cell.state).toStrictEqual({ events: pending, pending, status: 'waiting' })
    } finally {
      cell.close()
    }
  })

  test('orders effects and removes a timer without settling a tool', async () => {
    const runtime = await Runtime.create()
    const cell = runtime.start({
      source: `
      text('before')
      const timer=setTimeout(()=>text('late'),20)
      store('x',1)
      const promise=tools.read({x:load('x')})
      clearTimeout(timer)
      image('data:image/png;base64,QQ==','low')
      yield_control()
      yield_control()
      text(await promise.catch(e=>e.message))
    `,
    })
    try {
      const call = { type: 'tool', id: 2, name: 'read', input: { x: 1 } }
      expect(cell.state).toStrictEqual({
        events: [
          { type: 'text', text: 'before' },
          { type: 'timer', id: 1, delayMs: 20 },
          { type: 'store', key: 'x', value: 1 },
          call,
          { type: 'timer-cleared', id: 1 },
          { type: 'image', dataUrl: 'data:image/png;base64,QQ==', detail: 'low' },
          { type: 'yield' },
          { type: 'yield' },
        ],
        pending: [call],
        status: 'waiting',
      })
      expect(() => cell.resolve({ id: 1, value: null })).toThrow('pending')
      expect(() => cell.proceed()).toThrow('paused')
      expect(cell.reject({ id: 2, message: 'missing' })).toStrictEqual({
        events: [{ type: 'text', text: 'missing' }],
        pending: [],
        status: 'done',
      })
    } finally {
      cell.close()
    }
    expect(() => runtime.start({ language: 'ts', source: '' })).toThrow('TypeScript')
    expect(() => runtime.start({ limits: { memoryBytes: 2 ** 32 }, source: '' })).toThrow('limit')
  })
})

describe('restore', () => {
  test('recovers pending calls without repeating effects', async () => {
    const runtime = await Runtime.create()
    const cell = runtime.start({ source: `store('x',7);text(await tools.a(load('x')))` })
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({
        events: [],
        pending: [{ type: 'tool', id: 1, input: 7, name: 'a' }],
        status: 'waiting',
      })
      expect(restored.resolve({ id: 1, value: 8 })).toStrictEqual({
        events: [{ type: 'text', text: '8' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
  })

  test('recovers an older call when a paused thaw reaches its next wait', async () => {
    const runtime = await Runtime.create()
    const cell = runtime.start({
      limits: { slice: 1000 },
      source: `
      const p=tools.slow()
      await tools.fast()
      for(let i=0;i<1000;i++){}
      text(await p)
    `,
    })
    resume(cell)
    expect(cell.resolve({ id: 2, value: null }).status).toBe('paused')
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({ events: [], pending: [], status: 'paused' })
      expect(resume(restored)).toStrictEqual({
        events: [],
        pending: [{ type: 'tool', id: 1, name: 'slow', input: null, omitted: true }],
        status: 'waiting',
      })
      restored.resolve({ id: 1, value: 'ok' })
      expect(resume(restored)).toStrictEqual({
        events: [{ type: 'text', text: 'ok' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
  })
})

describe('run', () => {
  test('keeps host exception details out of the guest', async () => {
    const runtime = await Runtime.create()
    expect(
      await runtime.run({
        source: `try {await tools.read()} catch(e){text(e.message)}`,
        tools: {
          read: () => {
            throw new Error('private host detail')
          },
        },
      }),
    ).toStrictEqual({ output: [{ text: 'Tool failed', type: 'text' }], status: 'done', stored: {} })
  })

  test('refuses an oversized batch before dispatch', async () => {
    const runtime = await Runtime.create()
    expect(
      await runtime.run({
        source: `
      const requests=[]
      for(let n=0;n<257;n++) requests.push(tools.read(n))
      await Promise.all(requests)
    `,
      }),
    ).toStrictEqual({
      error: { message: 'More than 256 pending calls.' },
      output: [],
      status: 'failed',
      stored: {},
    })
  })

  test('overlaps tools, fires a timer and carries writes across waits', async () => {
    const runtime = await Runtime.create({ typescript: true })
    const gate = Promise.withResolvers<number>()
    const events: string[] = []
    expect(
      await runtime.run({
        language: 'ts',
        onEvent: (event) => events.push(event.type),
        source: `
      const values:number[]=await Promise.all([tools.first(),tools.second(load('x'))])
      await new Promise(resolve=>setTimeout(resolve,1))
      store('values',values)
      text(values)
      try {await tools.toString()} catch(e){text(e.message)}
    `,
        stored: { x: 2 },
        tools: {
          first: () => gate.promise,
          second: (input, context) => {
            gate.resolve(context.id + 1)
            return input
          },
        },
      }),
    ).toStrictEqual({
      output: [
        { type: 'text', text: '[3,2]' },
        { type: 'text', text: 'Unknown tool: toString' },
      ],
      status: 'done',
      stored: { x: 2, values: [3, 2] },
    })
    expect(events).toStrictEqual(['tool', 'tool', 'timer', 'store', 'text', 'tool', 'text'])
  })

  test('returns diagnostics for a stalled promise and a depleted budget', async () => {
    const runtime = await Runtime.create()
    expect(await runtime.run({ source: 'await new Promise(()=>{})' })).toStrictEqual({
      error: { message: 'The cell waits without a pending call.' },
      output: [],
      status: 'failed',
      stored: {},
    })
    expect(await runtime.run({ limits: { maxChecks: 1 }, source: 'for(;;){}' })).toStrictEqual({
      error: { message: 'the cell ran past its step budget' },
      output: [],
      status: 'failed',
      stored: {},
    })
  })

  test('lets the host cancel a CPU-bound guest without a tool call', async () => {
    const runtime = await Runtime.create()
    const controller = new AbortController()
    const result = runtime.run({
      signal: controller.signal,
      source: 'for(;;){}',
      limits: { maxChecks: 1_000 },
    })
    controller.abort('stop')
    await expect(result).rejects.toBe('stop')
  })

  test('aborts a tool that never answers and preserves the reason', async () => {
    const runtime = await Runtime.create()
    const controller = new AbortController()
    const started = Promise.withResolvers<AbortSignal>()
    const result = runtime.run({
      signal: controller.signal,
      source: 'await tools.hold()',
      tools: {
        hold: (_input, context) => {
          started.resolve(context.signal)
          return new Promise<null>(() => {})
        },
      },
    })
    const signal = await started.promise
    controller.abort('stop')
    await expect(result).rejects.toBe('stop')
    expect(signal.reason).toBe('stop')
  })
})
