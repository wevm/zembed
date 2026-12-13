/**
 * Drives real JavaScript and TypeScript modules through the public wasm host.
 * @module
 */
import * as Sync from 'node:fs'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import { type Cell, Runtime } from 'zembed'

function resume(cell: Cell) {
  for (let i = 0; i < 1000 && cell.state.status === 'paused'; i++) cell.proceed()
  return cell.state
}

describe('create', () => {
  test('inherits, restricts and restores independent grants on the same runtime', async () => {
    const search = () => 'found'
    const tools = { search }
    const env = ['NODE_ENV']
    const runtime = await Runtime.create({
      lib: ['web', 'node', 'web'],
      tools,
      sandbox: { env },
      limits: { memoryBytes: 16 << 20, maxChecks: 4 },
    })
    tools.search = () => 'changed'
    env.length = 0
    const source = `text([await tools.search().catch(() => null),process.env.NODE_ENV ?? null])`
    for (const useTools of [true, false])
      for (const useEnv of [true, false]) {
        const result = await runtime.run({
          source,
          ...(useTools ? {} : { tools: {} }),
          ...(useEnv ? {} : { sandbox: {} }),
        })
        expect(result).toStrictEqual({
          output: [
            {
              type: 'text',
              text: JSON.stringify([useTools ? 'found' : null, useEnv ? 'test' : null]),
            },
          ],
          stored: {},
          status: 'done',
        })
      }
    for (const options of [
      { tools },
      { tools: { extra: search } },
      { sandbox: { env: ['HOME'] } },
      { sandbox: { net: { allow: ['example.org'] } } },
      { limits: { maxChecks: 0 } },
      { limits: { maxChecks: 5 } },
      { limits: { memoryBytes: (1 << 20) - 1 } },
      { limits: { memoryBytes: 17 << 20 } },
    ])
      await expect(runtime.run({ source, ...options })).rejects.toThrow('policy')
    expect(
      (await runtime.run({ source, tools: { search }, limits: { maxChecks: 3 } })).output,
    ).toStrictEqual([{ type: 'text', text: '["found","test"]' }])
  })

  test('keeps journal adapters across a pending call without replaying earlier draws', async () => {
    const numbers = [41, 42]
    const clock = { wall: () => numbers.shift()!, monotonic: () => 9 }
    const random = {
      number: () => 0.125,
      bytes: (length: number) => new Uint8Array(length).fill(17),
    }
    const runtime = await Runtime.create({ lib: ['web'], sandbox: { clock, random } })
    const cell = runtime.start({
      sandbox: {},
      source: `const n=Date.now(); await tools.checkpoint(); text([n,+new Date(),performance.now(),Math.random(),crypto.getRandomValues(new Uint8Array(2)).toHex()])`,
    })
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.restore({ snapshot })
    try {
      expect(restored.state.events).toStrictEqual([])
      expect(restored.resolve({ id: 1, value: null })).toStrictEqual({
        events: [{ type: 'text', text: '[41,42,9,0.125,"1111"]' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
    await expect(
      runtime.run({ source: '', sandbox: { clock: { ...clock, wall: () => 0 } } }),
    ).rejects.toThrow('policy')
    await expect(
      runtime.run({ source: '', sandbox: { random: { ...random, number: () => 0 } } }),
    ).rejects.toThrow('policy')
  })

  test('confines real workspace mutations and checks both rename endpoints', async () => {
    const root = await Fs.mkdtemp(`${Os.tmpdir()}/zembed-workspace-`)
    try {
      const provider = (request: Runtime.FileRequest): Runtime.Json => {
        const file = (name: string) => root + name.slice('/work'.length)
        if (request.op === 'rename') Sync.renameSync(file(request.from), file(request.to))
        else {
          const name = file(request.path)
          if (request.op === 'read') {
            if (!Sync.existsSync(name)) return { kind: 'none' }
            if (Sync.statSync(name).isDirectory()) return { kind: 'dir' }
            return { kind: 'file', data: Sync.readFileSync(name, 'base64') }
          }
          if (request.op === 'write') Sync.writeFileSync(name, request.data, 'base64')
          if (request.op === 'remove') Sync.unlinkSync(name)
        }
        return {}
      }
      const fs = { provider, read: ['/work'], write: ['/work'] }
      const runtime = await Runtime.create({ lib: ['node'], sandbox: { fs } })
      const source = `const fs=require('fs'); fs.writeFileSync('a','one'); fs.renameSync('a','b'); text(fs.readFileSync('b','utf8'))`
      expect(await runtime.run({ source })).toStrictEqual({
        output: [{ type: 'text', text: 'one' }],
        status: 'done',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const narrow = { fs: { ...fs, read: ['/work/b'], write: [] } }
      const opened = runtime.start({
        source: `const fs = require('fs')
          const fd = fs.openSync('b','r+')
          await tools.checkpoint()
          try { fs.writeSync(fd,'two') } catch { text('revoked') }`,
      })
      const snapshot = opened.snapshot()
      opened.close()
      const resumed = runtime.restore({ snapshot, sandbox: narrow })
      try {
        expect(resumed.resolve({ id: 1, value: null })).toStrictEqual({
          events: [{ type: 'text', text: 'revoked' }],
          status: 'done',
          pending: [],
        })
      } finally {
        resumed.close()
      }
      const check = await runtime.run({
        sandbox: narrow,
        source: `const fs = require('fs')
          text(fs.readFileSync('b','utf8'))
          try { fs.readFileSync('bad') } catch { text('no read') }
          try { fs.writeFileSync('b','two') } catch { text('no write') }`,
      })
      expect(check).toStrictEqual({
        output: ['one', 'no read', 'no write'].map((text) => ({ type: 'text', text })),
        status: 'done',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const restricted = { fs: { ...fs, write: ['/work/b'] } }
      expect(
        (await runtime.run({ sandbox: restricted, source: `require('fs').renameSync('b','bad')` }))
          .status,
      ).toBe('failed')
      expect(await Fs.readdir(root)).toStrictEqual(['b'])
      for (const grant of [
        { ...fs, read: ['/work2'] },
        { ...fs, write: ['/work/../bad'] },
        { ...fs, provider: () => null },
      ])
        await expect(runtime.run({ source, sandbox: { fs: grant } })).rejects.toThrow('policy')
      expect((await runtime.run({ source: `require('fs').unlinkSync('b')` })).status).toBe('done')
      expect(await Fs.readdir(root)).toStrictEqual([])
    } finally {
      await Fs.rm(root, { recursive: true, force: true })
    }
  })

  test('rejects unavailable libraries, ambiguous images and unsupported permissions', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-web.wasm', import.meta.url))
    const image = await WebAssembly.compile(bytes)
    const runtime = await Runtime.create({ image, lib: ['esnext', 'web'] })
    await expect(Runtime.create({ limits: { memoryBytes: 0 } })).rejects.toThrow('policy')
    await expect(Runtime.create({ limits: { memoryBytes: 2 ** 32 } })).rejects.toThrow('policy')
    await expect(Runtime.create({ limits: { maxChecks: -1 } })).rejects.toThrow('policy')
    const bad = await runtime.run({
      sandbox: { random: { number: () => 1, bytes: () => new Uint8Array(0) } },
      source: `try { Math.random() } catch { text('invalid number') }
        try { crypto.getRandomValues(new Uint8Array(1)) } catch { text('invalid bytes') }`,
    })
    expect(bad.output).toStrictEqual([
      { type: 'text', text: 'invalid number' },
      { type: 'text', text: 'invalid bytes' },
    ])
    const source = `text(await fetch('https://example.org').then(()=>true,()=>false))`
    expect(
      (await runtime.run({ source, sandbox: { net: { allow: ['other.example.org'] } } })).output,
    ).toStrictEqual([{ type: 'text', text: 'false' }])
    await expect(Runtime.create({ image, module: image })).rejects.toThrow('policy')
    await expect(Runtime.create({ image, lib: ['node'] })).rejects.toThrow('mismatch')
    await expect(Runtime.create({ image, sandbox: { env: ['HOME'] } })).rejects.toThrow(
      'compatible',
    )
    await expect(Runtime.create({ lib: ['bogus' as 'web'] })).rejects.toThrow('Unknown library')
    await expect(Runtime.create({ sandbox: { tools: {} } as Runtime.Sandbox })).rejects.toThrow(
      'policy',
    )
    await expect(Runtime.create({ tools: { __zembedFetch: () => null } })).rejects.toThrow('policy')
  })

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
  test('requires fresh workspace authorization and respects a tighter fuel ceiling', async () => {
    const sandbox = {
      fs: { read: ['/work/x'], provider: () => ({ kind: 'file', data: 'b2s=' }) },
    }
    const first = await Runtime.create({ lib: ['node'], sandbox })
    const cell = first.start({
      source: `await tools.stop();
        try { text(require('fs').readFileSync('x','utf8')) } catch { text('denied') }
        for(let i=0;i<100000;i++) {}`,
    })
    const snapshot = cell.snapshot().slice()
    cell.close()
    const fresh = await Runtime.create({ lib: ['node'], sandbox })
    const sliced = fresh.restore({ snapshot, limits: { slice: 1000 } })
    try {
      expect(sliced.resolve({ id: 1, value: null }).status).toBe('paused')
    } finally {
      sliced.close()
    }
    for (const grant of [{}, { sandbox }, { sandbox, limits: { maxChecks: 1 } }]) {
      const restored = fresh.restore({ snapshot, ...grant })
      try {
        const result = restored.resolve({ id: 1, value: null })
        if (grant.limits) expect(result.status).toBe('failed')
        else {
          expect(result.status).toBe('done')
          expect(result.events).toStrictEqual([
            { type: 'text', text: grant.sandbox ? 'ok' : 'denied' },
          ])
        }
      } finally {
        restored.close()
      }
    }
  })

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
